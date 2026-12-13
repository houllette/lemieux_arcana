defmodule LemieuxArcana.AutomaticClientTest do
  use ExUnit.Case, async: true
  alias Lemieux.Harness
  alias Lemieux.Providers.Scripted
  alias LemieuxArcana.TestRepo

  @grant %{
    "server" => "handbook",
    "automatic" => true,
    "epoch" => "staff-v1",
    "timeout_ms" => 5000
  }

  test "a personal server and affirmative grant are both required" do
    for grant <- [
          Map.delete(@grant, "automatic"),
          Map.put(@grant, "collection", "other"),
          Map.put(@grant, "automatic", false),
          Map.put(@grant, "timeout_ms", 0),
          Map.put(@grant, "epoch", "   "),
          Map.delete(@grant, "epoch")
        ] do
      assert {:error, _} = LemieuxArcanaClient.init(config: grant)
    end

    for origin <- ~w(project explicit) do
      server = %{
        "name" => "handbook",
        "transport" => "stdio",
        "source" => origin,
        "command" => "/bin/false"
      }

      harness = Harness.new(mcp_servers: [server])
      assert {:ok, applied} = Harness.assemble(harness, [{LemieuxArcanaClient, config: @grant}])
      assert applied.hooks == harness.hooks
      assert Enum.any?(applied.notices, &String.contains?(&1, "personal"))
    end
  end

  @tag :postgres
  @tag :release
  @tag :tmp_dir
  @tag capture_log: true
  @tag timeout: :timer.minutes(2)
  test "automatic retrieval reuses the negotiated client, checks policy and keeps excerpts request-local",
       c do
    start_supervised!({Lemieux.Supervisor, name: __MODULE__})
    id = Ecto.UUID.generate()

    for {collection, text} <- [
          {id, "Semaphore retry policy. " <> String.duplicate("Wait. ", 60) <> "Limit seven."},
          {"other-" <> id, "Semaphore private."}
        ] do
      assert {:ok, _} =
               Arcana.ingest(text,
                 repo: TestRepo,
                 collection: collection,
                 source_id: "guide",
                 graph: false
               )
    end

    server = %{
      "name" => "handbook",
      "transport" => "stdio",
      "source" => "personal",
      "command" => Path.expand(System.fetch_env!("LEMIEUX_ARCANA_EXECUTABLE")),
      "args" => ["serve"],
      "env" => %{
        "LEMIEUX_ARCANA_DATABASE_URL" => "${LEMIEUX_ARCANA_TEST_URL}",
        "LEMIEUX_ARCANA_MODE" => "keyword",
        "LEMIEUX_ARCANA_COLLECTION" => id
      }
    }

    for decision <- [:allow, :deny, :deny_fetch, :rewrite_search] do
      provider = Scripted.new([Scripted.complete("ok")])
      owner = self()

      policy = fn call, _context ->
        send(owner, {:check, call.name, call.arguments})

        case {decision, call.name} do
          {:deny, _} -> {:deny, "No automatic retrieval"}
          {:deny_fetch, "handbook__knowledge_fetch"} -> {:deny, "No fetch"}
          {:rewrite_search, "handbook__knowledge_search"} -> {:rewrite, %{"query" => "private"}}
          _ -> :allow
        end
      end

      assert {:ok, harness} =
               Harness.assemble(
                 Harness.new(tools: [], hooks: [before_tool_call: policy], mcp_servers: [server]),
                 [{LemieuxArcanaClient, config: @grant}]
               )

      assert {:ok, result} =
               Lemieux.run("semaphore",
                 supervisor: __MODULE__,
                 store: Lemieux.Store.JSONL.new(c.tmp_dir),
                 cwd: c.tmp_dir,
                 model: "test:scripted",
                 provider: provider,
                 harness: harness,
                 mcp_grace_ms: 15_000
               )

      assert result.stop_reason == :stop
      assert [request] = Scripted.requests(provider)
      assert_receive {:check, "handbook__knowledge_search", %{"query" => "semaphore"}}
      evidence = Enum.filter(request.entries, &(&1.payload["source"] == "source_memory"))

      if decision in [:allow, :deny_fetch] do
        assert_receive {:check, "handbook__knowledge_fetch", %{"key" => _, "revision" => _}}
      else
        refute_receive {:check, "handbook__knowledge_fetch", _}, 50
      end

      if decision == :allow do
        assert [passage] = evidence
        assert passage.payload["text"] =~ "Limit seven"
        refute passage.payload["text"] =~ "private"
      else
        assert evidence == []
      end

      refute Enum.any?(result.entries, &(&1.payload["source"] == "source_memory"))
    end
  end
end
