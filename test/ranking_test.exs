defmodule LemieuxArcana.RankingTest do
  use ExUnit.Case, async: true
  alias Arcana.Graph.{Entity, EntityMention, Relationship, RelationshipEvidence}
  alias Lemieux.Extensions.Knowledge
  alias LemieuxArcana.TestRepo, as: Repo
  @moduletag :postgres

  setup do
    collection = Ecto.UUID.generate()
    first = ingest(collection, "alpha", "Retry policy summary.")
    second = ingest(collection, "beta", "Retry must wait seven seconds.")
    foreign = ingest("external-" <> collection, "secret", "Private retry information.")
    opts = [repo: Repo, collections: [collection], authorize: fn _ -> :allow end, epoch: "1"]
    %{opts: opts, first: first, second: second, foreign: foreign}
  end

  test "reranking sees only authorized candidate text and can reorder or filter but cannot replace it",
       c do
    parent = self()

    rerank = fn question, candidates, _ ->
      send(parent, {question, candidates})
      chosen = Enum.find(candidates, &String.contains?(&1.text, "seven"))
      {:ok, [%{chosen | text: "invented"}]}
    end

    assert {:ok, %{"matches" => [best]}} = search(c, "retry", reranker: rerank, max_results: 1)
    assert_receive {"retry", candidates}
    assert length(candidates) == 2
    assert Enum.all?(candidates, &(Enum.sort(Map.keys(&1)) == [:id, :text]))
    refute inspect(candidates) =~ "Private"
    assert best["excerpt"] == "Retry must wait seven seconds."
    assert best["key"] == c.second.chunk
  end

  test "an unavailable ranker, duplicate or guessed candidate cannot silently fall back", c do
    for rerank <- [
          fn _, _, _ -> {:error, :offline} end,
          fn _, [one | _], _ -> {:ok, [one, one]} end,
          fn _, _, _ -> {:ok, [%{id: c.foreign.chunk}]} end
        ] do
      assert {:error, :unavailable} = search(c, "retry", reranker: rerank)
    end

    assert {:ok, %{"matches" => []}} = search(c, "retry", reranker: fn _, _, _ -> {:ok, []} end)
  end

  test "a withdrawal during ranking invalidates the selected batch", c do
    rerank = fn _, candidates, _ ->
      :ok = Arcana.delete(c.first.id, repo: Repo)
      {:ok, candidates}
    end

    assert {:error, :unavailable} = search(c, "retry", reranker: rerank)
  end

  test "only an explicit graph policy retrieves published mentions and relationship evidence",
       c do
    name = "Zephyr"
    entity = entity(c.first, name)
    other = entity(c.second, "Foxtrot")
    foreign = entity(c.foreign, name)
    mention(entity, c.first)
    mention(foreign, c.foreign)
    # Even a malformed cross-collection link must be harmless.
    mention(entity, c.foreign)

    relation =
      insert(Relationship, %{source_id: entity.id, target_id: other.id, type: "depends_on"})

    for doc <- [c.second, c.foreign],
        do: insert(RelationshipEvidence, %{relationship_id: relation.id, chunk_id: doc.chunk})

    assert {:ok, %{"matches" => []}} = search(c, name)
    assert {:ok, %{"matches" => [one]}} = search(c, "ZEPHYR", graph: :mentions)
    assert one["key"] == c.first.chunk
    assert {:ok, %{"matches" => [a, b]}} = search(c, name, graph: :relationships)
    assert [a["key"], b["key"]] == [c.first.chunk, c.second.chunk]
    :ok = Arcana.delete(c.second.id, repo: Repo)
    assert {:ok, %{"matches" => [current]}} = search(c, name, graph: :relationships)
    assert current["key"] == c.first.chunk
  end

  defp search(c, query, extra \\ []) do
    assert {:ok, state} = LemieuxArcana.init(Keyword.merge(c.opts, extra))
    [tool, _] = Knowledge.tools(state)
    Knowledge.call(tool, %{"query" => query}, %{})
  end

  defp ingest(name, source, text) do
    {:ok, doc} =
      Arcana.ingest(text, repo: Repo, collection: name, source_id: source, graph: false)

    chunk = Repo.get_by!(Arcana.Chunk, document_id: doc.id)
    %{id: doc.id, chunk: chunk.id, collection: doc.collection_id}
  end

  defp entity(doc, name),
    do: insert(Entity, %{name: name, type: "topic", collection_id: doc.collection})

  defp mention(entity, doc),
    do: insert(EntityMention, %{entity_id: entity.id, chunk_id: doc.chunk})

  defp insert(module, attrs), do: Repo.insert!(module.changeset(struct(module), attrs))
end
