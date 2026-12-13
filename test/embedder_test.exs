defmodule LemieuxArcana.EmbedderTest do
  use ExUnit.Case, async: true

  alias Lemieux.Embeddings
  alias LemieuxArcana.Embedder

  test "delegates by intent, limits batch sizes and preserves order" do
    parent = self()

    encoder =
      Embeddings.new("test", fn intent, texts ->
        send(parent, {intent, length(texts)})
        {:ok, for(text <- texts, do: [String.to_integer(text), 1])}
      end)

    config = {Embedder, encoder: encoder, dimensions: 2}
    assert Arcana.Embedder.dimensions(config) == 2
    assert {:ok, [42.0, 1.0]} = Arcana.Embedder.embed(config, "42", intent: :query)
    assert_receive {:query, 1}
    assert {:ok, vectors} = Arcana.Embedder.embed_batch(config, Enum.map(1..129, &to_string/1))
    assert Enum.map(vectors, &hd/1) == Enum.map(1..129, &(&1 * 1.0))
    assert_receive {:document, 128}
    assert_receive {:document, 1}
  end

  test "the configured dimension must match every vector" do
    encoder = Embeddings.new("bad", fn _, _ -> {:ok, [[1, 2, 3]]} end)
    assert {:error, :dimension_mismatch} = Embedder.embed("a", encoder: encoder, dimensions: 4)
    assert {:error, :invalid_configuration} = Embedder.embed("a", [])

    assert {:error, :invalid_configuration} =
             Embedder.embed("a", encoder: encoder, dimensions: 3, intent: :bad)
  end
end
