defmodule LemieuxArcana.Source do
  @moduledoc """
  A PostgreSQL source. Both operations resolve published chunks through the
  authorized collections. Search supplies ranked IDs only. A separate scoped
  read keeps arbitrary document metadata and stale search text out of results.
  """
  @behaviour Lemieux.Extensions.Knowledge.Source
  import Ecto.Query
  alias Arcana.{Chunk, Collection, Document}
  alias LemieuxArcana.{Graph, Ranking}

  @derive {Inspect, only: [:mode, :threshold]}
  @enforce_keys [:repo, :collections, :mode, :threshold, :encoder]
  defstruct [:repo, :collections, :mode, :threshold, :encoder, :reranker, graph: false]

  @defaults %{keyword: 0.0, vector: 0.5, hybrid: 0.25}

  @doc false
  @spec new(options :: keyword()) :: {:ok, struct()} | {:error, atom()}
  def new(options) do
    with {:ok, opts} <-
           Keyword.validate(options, [
             :collections,
             :repo,
             :threshold,
             :reranker,
             graph: false,
             mode: :keyword
           ]),
         repo when is_atom(repo) <- opts[:repo],
         true <-
           Code.ensure_loaded?(repo) and function_exported?(repo, :__adapter__, 0) and
             repo.__adapter__() == Ecto.Adapters.Postgres,
         names when length(names) in 1..8 <- opts[:collections],
         true <- Enum.all?(names, &name?/1) and Enum.uniq(names) == names,
         true <-
           opts[:graph] in [false, :mentions, :relationships] and Ranking.valid?(opts[:reranker]),
         {:ok, default} <- Map.fetch(@defaults, opts[:mode]),
         threshold when is_number(threshold) and threshold >= 0 and threshold <= 1 <-
           Keyword.get(opts, :threshold, default) do
      {:ok,
       %__MODULE__{
         repo: repo,
         collections: Enum.sort(names),
         mode: opts[:mode],
         graph: opts[:graph],
         reranker: opts[:reranker],
         threshold: threshold,
         encoder: encoder(opts[:mode])
       }}
    else
      _ -> {:error, :invalid_configuration}
    end
  end

  defp name?(name),
    do:
      is_binary(name) and byte_size(name) in 1..128 and String.valid?(name) and
        String.trim(name) != ""

  @doc false
  @spec scope(state :: struct()) :: String.t()
  def scope(state) do
    identity = [
      Atom.to_string(state.repo),
      state.collections,
      Atom.to_string(state.mode),
      state.threshold,
      Atom.to_string(state.graph),
      not is_nil(state.reranker)
    ]

    :crypto.hash(:sha256, JSON.encode!(identity)) |> Base.encode16(case: :lower)
  end

  @impl true
  def search(state, query, limit) do
    # Arcana's embedder is application-wide. Never mutate it from a request
    # worker, and withhold the query if it has changed since assembly.
    pool = Ranking.limit(state, limit)

    with true <- state.encoder == encoder(state.mode),
         {:ok, hits} <- Arcana.search(query, search_options(state, pool)),
         ids = candidates(state, query, hits, pool),
         {:ok, rows} <- fetch(state, ids) do
      Ranking.order(state, query, rows, limit)
    else
      _ -> {:error, :unavailable}
    end
  end

  defp candidates(state, query, hits, pool) do
    ids = for hit <- hits, is_number(hit.score) and hit.score >= state.threshold, do: hit.id
    (Graph.ids(state, query, pool) ++ ids) |> Enum.uniq() |> Enum.take(pool)
  end

  defp encoder(:keyword), do: nil
  defp encoder(_mode), do: Arcana.embedder()

  # Arcana merges application defaults into per-call options, including
  # optional inference stages. A search must never silently start a second
  # model loop or search all collections.
  defp search_options(state, limit) do
    [
      repo: state.repo,
      collection: state.collections,
      strict_collections: true,
      vector_store: :pgvector,
      mode: state.mode,
      threshold: state.threshold,
      limit: limit,
      graph: false,
      rewriter: nil,
      reranker: false,
      vector_weight: 0.5,
      keyword_weight: 0.5
    ]
  end

  @impl true
  def fetch(_, []), do: {:ok, []}

  def fetch(state, keys) do
    if Enum.all?(keys, &uuid?/1) do
      rows =
        state.repo.all(
          from(c in Chunk,
            join: d in Document,
            on: d.id == c.document_id,
            join: a in Collection,
            on: a.id == d.collection_id,
            where: c.id in ^keys and a.name in ^state.collections and d.status == :completed,
            select: {c.id, d.id, d.source_id, c.chunk_index, c.text}
          )
        )

      indexed =
        Map.new(rows, fn {id, doc, source, index, text} ->
          {id, %{key: id, document_id: doc, locator: locator(source, index), excerpt: text}}
        end)

      {:ok, for(key <- keys, row = Map.get(indexed, key), do: row)}
    else
      {:ok, []}
    end
  end

  defp uuid?(key), do: Ecto.UUID.cast(key) == {:ok, key}

  defp locator(source, index) when is_binary(source) and byte_size(source) in 1..210,
    do: "#{source} · chunk #{index + 1}"

  defp locator(_, index), do: "chunk #{index + 1}"
end
