defmodule LemieuxArcana.Ranking do
  @moduledoc false

  @spec valid?(term()) :: boolean()
  def valid?(nil), do: true
  def valid?(fun) when is_function(fun, 3), do: true

  def valid?({module, opts}) when is_atom(module),
    do:
      Keyword.keyword?(opts) and Code.ensure_loaded?(module) and
        function_exported?(module, :rerank, 3)

  def valid?(_), do: false

  @spec limit(state :: struct(), limit :: pos_integer()) :: pos_integer()
  def limit(%{reranker: nil}, n), do: n
  def limit(_, n), do: min(n * 3, 16)

  @spec order(state :: struct(), query :: String.t(), rows :: [map()], limit :: pos_integer()) ::
          {:ok, [map()]} | {:error, :unavailable}
  def order(%{reranker: nil}, _, rows, _), do: {:ok, rows}
  def order(_, _, [], _), do: {:ok, []}

  def order(state, query, rows, n) do
    candidates = for row <- rows, do: %{id: row.key, text: row.excerpt}
    original = Map.new(rows, &{&1.key, &1})

    # Arcana's search-level reranking falls back to the original order on
    # failure. Here filtering may be intentional. Honor it and abstain on
    # error. Only the ID and order are trusted, never replacement content.
    with true <- Enum.all?(rows, &(byte_size(&1.excerpt) in 1..4096)),
         {:ok, ranked} when length(ranked) <= length(rows) <-
           run(state.reranker, query, candidates),
         true <- Enum.all?(ranked, &match?(%{id: id} when is_map_key(original, id), &1)),
         ids = Enum.map(ranked, & &1.id),
         true <- ids == Enum.uniq(ids),
         selected = Enum.take(ids, n),
         {:ok, fresh} <- LemieuxArcana.Source.fetch(state, selected),
         true <- fresh == Enum.map(selected, &Map.fetch!(original, &1)) do
      {:ok, fresh}
    else
      _ -> {:error, :unavailable}
    end
  end

  defp run({module, opts}, query, rows), do: module.rerank(query, rows, opts)
  defp run(fun, query, rows), do: fun.(query, rows, [])
end
