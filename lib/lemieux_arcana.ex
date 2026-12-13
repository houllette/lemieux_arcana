defmodule LemieuxArcana do
  @moduledoc """
  Read-only Arcana knowledge for a Lemieux harness.

  Mount once per authorized corpus. An application supplies a supervised
  :repo, a nonempty list of :collections, an :epoch (change on policy or
  index changes), and an :authorize callback that returns :allow only for
  callers entitled to the entire corpus. This package starts no services.

  The default :mode is :keyword. A tool-only keyword lookup with no exact
  match or score cutoff may retry with at least three distinct terms and
  half the query covered. Use keyword_fallback: false to require all terms.
  Choosing :hybrid or :vector permits
  Arcana's configured embedder to process queries. :threshold sets the
  minimum score for the chosen mode. The host owns document ingestion.
  A :reranker accepts an Arcana.Reranker module and options tuple or
  a three-argument function. Only authorized IDs and texts are sent.
  Set :graph to :mentions or :relationships for exact entity lookup
  against the host's published Arcana graph. Graph hits precede ordinary
  search hits and cite the original text. Both stages default to off.
  Use :retrieval, :max_results, :max_bytes and :timeout_ms as described in
  Lemieux.Extensions.Knowledge. Only :automatic and :both add passive context.
  """
  @behaviour Lemieux.Extension
  alias Lemieux.Extensions.Knowledge
  alias LemieuxArcana.Source

  @impl true
  def init(opts) do
    {source, common} =
      Keyword.split(opts, [
        :repo,
        :collections,
        :mode,
        :threshold,
        :reranker,
        :graph,
        :keyword_fallback
      ])

    with false <- Keyword.has_key?(common, :source) or Keyword.has_key?(common, :scope),
         {:ok, backend} <- Source.new(source, Keyword.get(common, :retrieval, :tool)) do
      Knowledge.init([source: {Source, backend}, scope: Source.scope(backend)] ++ common)
    else
      _ -> {:error, :invalid_arcana_configuration}
    end
  end

  @impl true
  defdelegate apply(harness, config), to: Knowledge

  @impl true
  def describe(%{source: {Source, backend}} = config) do
    Knowledge.describe(config)
    |> Map.merge(%{
      "mode" => Atom.to_string(backend.mode),
      "collection_count" => length(backend.collections),
      "keyword_fallback" => backend.keyword_fallback,
      "graph" => Atom.to_string(backend.graph),
      "reranking" => not is_nil(backend.reranker),
      "threshold" => backend.threshold
    })
  end
end
