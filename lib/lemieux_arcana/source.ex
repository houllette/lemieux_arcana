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
  defstruct [
    :repo,
    :collections,
    :mode,
    :threshold,
    :encoder,
    :reranker,
    keyword_fallback: false,
    graph: false
  ]

  @defaults %{keyword: 0.0, vector: 0.5, hybrid: 0.25}

  @doc false
  @spec new(options :: keyword(), retrieval :: atom()) :: {:ok, struct()} | {:error, atom()}
  def new(options, retrieval) do
    with {:ok, opts} <-
           Keyword.validate(options, [
             :collections,
             :repo,
             :threshold,
             :reranker,
             keyword_fallback: true,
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
         true <- is_boolean(opts[:keyword_fallback]),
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
         keyword_fallback:
           opts[:keyword_fallback] and opts[:mode] == :keyword and retrieval == :tool and
             threshold == 0,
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
      state.keyword_fallback,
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

    case Graph.ids(state, query, pool) ++ ids do
      [] when state.keyword_fallback -> partial_matches(state, query, pool)
      ids -> ids |> Enum.uniq() |> Enum.take(pool)
    end
  end

  # PostgreSQL's plain text query requires every term. A full question
  # often contains a few words that the passage doesn't. Relax this only
  # for explicit tools with no cutoff, after the strict lookup succeeded
  # with zero matches. Never drop a host-provided source restriction.
  defp partial_matches(state, query, pool) do
    restricted? = Arcana.Config.merge_app_opts([], :search)[:source_id] != nil

    if restricted? or length(Lemieux.Memory.search_terms(query)) < 4 do
      []
    else
      state.repo.all(partial_query(state, query, pool))
    end
  end

  # Keep both tokenization and ranking in PostgreSQL with Arcana's English
  # dictionary. The subqueries keep text in the authorized scope. OFFSET 0
  # avoids rebuilding the vector for each reference after query flattening.
  defp partial_query(state, query, pool) do
    documents =
      from(c in scoped(state),
        select: %{id: c.id, terms: fragment("to_tsvector('english', ?)", c.text)},
        offset: 0
      )

    scored =
      from(c in subquery(documents),
        cross_join:
          q in fragment(
            "SELECT tsvector_to_array(to_tsvector('english', ?::text)) AS words, plainto_tsquery('english', ?::text) AS pattern",
            ^query,
            ^query
          ),
        select: %{
          id: c.id,
          hits: fragment("length(?) - length(ts_delete(?, ?))", c.terms, c.terms, q.words),
          size: fragment("cardinality(?)", q.words),
          rank: fragment("ts_rank(?, ?)", c.terms, q.pattern)
        },
        offset: 0
      )

    from(s in subquery(scored),
      where: s.hits >= 3 and s.hits * 2 >= s.size,
      order_by: [desc: s.hits, desc: s.rank, asc: s.id],
      select: s.id,
      limit: ^pool
    )
  end

  defp scoped(state) do
    from(c in Chunk,
      join: d in Document,
      on: d.id == c.document_id,
      join: a in Collection,
      on: a.id == d.collection_id,
      where: a.name in ^state.collections and d.status == :completed
    )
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
          from([c, d] in scoped(state),
            where: c.id in ^keys,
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
