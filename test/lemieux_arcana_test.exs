defmodule LemieuxArcanaTest do
  use ExUnit.Case, async: true

  alias Lemieux.Extensions.Knowledge
  alias LemieuxArcana.TestRepo, as: Repo

  @moduletag :tmp_dir

  setup do
    id = Ecto.UUID.generate()
    team = "team-" <> id
    opts = [repo: Repo, collections: [team], authorize: fn _ -> :allow end, epoch: "1"]
    %{opts: opts, team: team, other: "secret-" <> id}
  end

  test "assembly needs an explicit, bounded collection grant", c do
    for key <- [:repo, :collections, :epoch, :authorize] do
      assert {:error, _} = LemieuxArcana.init(Keyword.delete(c.opts, key))
    end

    for invalid <- [[], :all, nil, [nil], [""], [" "], ["team", :all], List.duplicate("x", 9)] do
      assert {:error, _} = LemieuxArcana.init(Keyword.put(c.opts, :collections, invalid))
    end

    for opts <- [
          [mode: :ask],
          [graph: true],
          [reranker: :implicit],
          [threshold: -1],
          [keyword_fallback: :maybe],
          [source: :all],
          [scope: :all]
        ] do
      assert {:error, _} = LemieuxArcana.init(opts ++ c.opts)
    end

    assert {:error, _} = LemieuxArcana.init([llm: :external] ++ c.opts)
    assert {:ok, state} = LemieuxArcana.init(c.opts)
    assert %{"mode" => "keyword", "retrieval" => "tool"} = LemieuxArcana.describe(state)
    refute inspect(LemieuxArcana.describe(state)) =~ c.team
  end

  describe "real Arcana and pgvector" do
    @describetag :postgres

    setup c do
      allowed = ingest(c.team, "webhooks.md", "Use retry jitter for delivery.")
      other = ingest(c.other, "other.md", "Never disclose private retry jitter.")
      ingest(c.team, "garden.md", "A garden tree needs water.")
      %{allowed: allowed, other_doc: other}
    end

    test "scopes keyword, vector and hybrid retrieval, including fetch by guessed key", c do
      for {mode, query} <- [
            keyword: "retry",
            vector: "space out attempts",
            hybrid: "space out attempts"
          ] do
        [search, fetch] = tools(c, mode: mode)
        assert {:ok, %{"matches" => [match]}} = Knowledge.call(search, %{"query" => query}, %{})
        assert match["excerpt"] == "Use retry jitter for delivery."
        assert match["document_id"] == c.allowed.id
        assert match["locator"] =~ "webhooks.md"

        assert {:ok, %{"passage" => row}} =
                 Knowledge.call(fetch, Map.take(match, ["revision", "key"]), %{})

        assert row["excerpt"] == match["excerpt"]
        [unknown, _] = tools(c, collections: [c.other])

        assert {:ok, %{"matches" => [foreign]}} =
                 Knowledge.call(unknown, %{"query" => "retry"}, %{})

        assert {:error, :not_found} =
                 Knowledge.call(fetch, Map.take(foreign, ["revision", "key"]), %{})

        assert {:error, :invalid_query} =
                 Knowledge.call(search, %{"query" => query, "collections" => [c.other]}, %{})
      end
    end

    test "explicit keyword search recovers a long question without expanding the corpus", c do
      query = "Which webhook delivery policy uses retry jitter?"
      ingest(c.other, "policy.md", "Private webhook delivery policy uses retry jitter.")
      [search, fetch] = tools(c, [])
      assert {:ok, %{"matches" => [match]}} = Knowledge.call(search, %{"query" => query}, %{})
      assert match["document_id"] == c.allowed.id

      assert {:ok, %{"passage" => passage}} =
               Knowledge.call(fetch, Map.take(match, ["revision", "key"]), %{})

      assert passage["excerpt"] == "Use retry jitter for delivery."

      for opts <- [
            [keyword_fallback: false],
            [retrieval: :automatic],
            [retrieval: :both],
            [threshold: 0.1]
          ] do
        [strict, _] = tools(c, opts)
        assert {:ok, %{"matches" => []}} = Knowledge.call(strict, %{"query" => query}, %{})
      end

      for weak <- [
            "retry jitter costs in Europe",
            "retry jitter delivery monthly pricing in Singapore dollars",
            "retry retry retry retry retry monthly"
          ] do
        assert {:ok, %{"matches" => []}} = Knowledge.call(search, %{"query" => weak}, %{})
      end

      # Prefer an all-term match over the relaxed one, even with slots left.
      full = ingest(c.team, "policy.md", "Our webhook delivery policy uses retry jitter.")
      assert {:ok, %{"matches" => [exact]}} = Knowledge.call(search, %{"query" => query}, %{})
      assert exact["document_id"] == full.id
    end

    test "a replacement or deletion invalidates earlier results", c do
      [search, fetch] = tools(c, [])
      assert {:ok, %{"matches" => [old]}} = Knowledge.call(search, %{"query" => "retry"}, %{})
      new = ingest(c.team, "webhooks.md", "Change retry to fixed delay.")
      assert {:error, :not_found} = Knowledge.call(fetch, Map.take(old, ["key", "revision"]), %{})
      assert {:ok, %{"matches" => [current]}} = Knowledge.call(search, %{"query" => "retry"}, %{})
      assert current["excerpt"] =~ "fixed delay"
      :ok = Arcana.delete(new.id, repo: Repo)
      assert {:ok, %{"matches" => []}} = Knowledge.call(search, %{"query" => "retry"}, %{})
    end

    test "unknown collection and withdrawn grants never fall back to the whole database", c do
      [unknown, _] = tools(c, collections: [c.team, "missing"])
      assert {:error, :unavailable} = Knowledge.call(unknown, %{"query" => "retry"}, %{})
      [denied, _] = tools(c, authorize: fn _ -> :deny end)
      assert {:error, :unauthorized} = Knowledge.call(denied, %{"query" => "retry"}, %{})
    end

    test "a tool-free Lemieux run receives the right citation and a verifiable receipt", c do
      alias Lemieux.{Harness, Store}
      alias Lemieux.Extensions.SourceMemory
      alias Lemieux.Providers.Scripted
      start_supervised!({Lemieux.Supervisor, name: __MODULE__})
      spec = {LemieuxArcana, [mode: :hybrid, retrieval: :automatic] ++ c.opts}
      assert {:ok, h} = Harness.assemble(Harness.new(tools: []), [spec])
      provider = Scripted.new([Scripted.complete("done")])

      assert {:ok, result} =
               Lemieux.run("space out attempts",
                 supervisor: __MODULE__,
                 store: Store.JSONL.new(c.tmp_dir),
                 harness: h,
                 model: "test:scripted",
                 provider: provider
               )

      assert [%{tools: [], entries: entries}] = Scripted.requests(provider)
      evidence = Enum.find(entries, &(&1.payload["source"] == "source_memory"))
      assert evidence.payload["text"] =~ "jitter"
      refute evidence.payload["text"] =~ "private"

      receipt =
        Enum.find(result.entries, &(&1.payload["namespace"] == "knowledge")).payload["value"]

      assert SourceMemory.delivered?(
               receipt,
               Enum.find(result.entries, &(&1.type == :request)).payload
             )

      assert hd(receipt["sources"])["document_id"] == c.allowed.id
    end
  end

  defp ingest(collection, id, text) do
    {:ok, doc} =
      Arcana.ingest(text,
        repo: Repo,
        collection: collection,
        source_id: id,
        replace: true,
        graph: false
      )

    doc
  end

  defp tools(c, options) do
    {:ok, state} = LemieuxArcana.init(Keyword.merge(c.opts, options))
    Knowledge.tools(state)
  end
end
