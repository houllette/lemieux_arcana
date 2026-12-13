defmodule LemieuxArcana.Embedder do
  @moduledoc """
  Use a host-approved Lemieux encoder for both Arcana ingestion and search.

  Set Arcana's :embedder to {LemieuxArcana.Embedder, encoder: encoder,
  dimensions: 384} at host startup. The configured size must agree with
  the entire index. Rebuild in a fresh collection if the model changes.
  """
  @behaviour Arcana.Embedder
  alias Lemieux.Embeddings

  @impl true
  def dimensions(opts), do: Keyword.fetch!(opts, :dimensions)

  @impl true
  def embed(text, opts) do
    with {:ok, [vector]} <- embed_batch([text], opts), do: {:ok, vector}
  end

  @impl true
  def embed_batch(texts, opts) do
    with %Embeddings{} = encoder <- opts[:encoder],
         intent when intent in [:query, :document] <- Keyword.get(opts, :intent, :document),
         size when size in 1..4096 <- opts[:dimensions] do
      texts
      |> Stream.chunk_every(128)
      |> Enum.reduce_while({:ok, []}, fn batch, {:ok, acc} ->
        case Embeddings.embed(encoder, intent, batch) do
          {:ok, [first | _] = vectors} when length(first) == size ->
            {:cont, {:ok, Enum.reverse(vectors, acc)}}

          {:ok, _} ->
            {:halt, {:error, :dimension_mismatch}}

          error ->
            {:halt, error}
        end
      end)
      |> floats()
    else
      _ -> {:error, :invalid_configuration}
    end
  end

  defp floats({:ok, reversed}),
    do: {:ok, Enum.reverse(Enum.map(reversed, fn vector -> Enum.map(vector, &(&1 * 1.0)) end))}

  defp floats(error), do: error
end
