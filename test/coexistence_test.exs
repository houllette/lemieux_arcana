defmodule LemieuxArcana.CoexistenceTest do
  use ExUnit.Case, async: true

  alias Lemieux.{Entry, Harness, Memory, Store}
  alias Lemieux.Extensions.{AgentMemory, SourceMemory}
  alias Lemieux.Providers.Scripted
  alias LemieuxArcana.TestRepo

  @moduletag :postgres
  @moduletag :tmp_dir
  @decision "Allow retry jitter in staging only."
  @passage "Use retry jitter with exponential backoff."

  setup %{tmp_dir: dir} do
    start_supervised!({Lemieux.Supervisor, name: __MODULE__})
    name = Ecto.UUID.generate()
    memory = [directory: Path.join(dir, "memory"), scope: {:project, name}]
    {:ok, writer} = Memory.new(memory)

    {:ok, saved} =
      Memory.record(writer, {"decision", Entry.new(:user, %{"text" => @decision})}, %{
        key: "retry.policy",
        excerpt: @decision
      })

    {:ok, reader} = Memory.new([access: :read_only] ++ memory)
    {:ok, document} = Arcana.ingest(@passage, repo: TestRepo, collection: name, graph: false)

    local =
      {AgentMemory, mode: :project, memory: reader, automatic_recall: true, timeout_ms: 5000}

    manual =
      {LemieuxArcana,
       repo: TestRepo,
       collections: [name],
       epoch: "1",
       authorize: fn _ -> :allow end,
       retrieval: :automatic,
       timeout_ms: 5000}

    %{local: local, manual: manual, reader: reader, saved: saved, document: document}
  end

  @tag capture_log: true
  test "decision and passage have independent delivery receipts in either extension order", c do
    for specs <- [[c.local, c.manual], [c.manual, c.local]] do
      {entries, first, retry} = run(c, specs, fn -> :ok end)
      assert first =~ @decision and first =~ @passage
      assert retry == first
      assert_verified(entries, "agent_memory.recall", ["selected", "reused"])
      assert_verified(entries, "knowledge", ["selected", "reused"])
    end

    assert {:ok, [row]} = Memory.list(c.reader)
    assert row == c.saved
  end

  @tag capture_log: true
  test "withdrawal before retry removes the document and leaves the decision intact", c do
    {entries, first, retry} =
      run(c, [c.manual, c.local], fn ->
        Arcana.delete(c.document.id, repo: TestRepo)
      end)

    assert first =~ @decision and first =~ @passage
    assert retry =~ @decision
    refute retry =~ @passage
    assert_verified(entries, "agent_memory.recall", ["selected", "reused"])
    assert_verified(entries, "knowledge", ["selected", "not_found"])
  end

  defp run(c, specs, change) do
    {:ok, harness} = Harness.assemble(Harness.new(tools: []), specs)

    fail_once = fn _ ->
      :ok = change.()
      Scripted.stream_timeout()
    end

    provider = Scripted.new([fail_once, Scripted.complete("done")])

    assert {:ok, result} =
             Lemieux.run("retry jitter",
               supervisor: __MODULE__,
               store: Store.JSONL.new(Path.join(c.tmp_dir, "sessions")),
               harness: harness,
               model: "test:scripted",
               provider: provider,
               provider_retry: [max_attempts: 1, base_delay_ms: 1, max_delay_ms: 1]
             )

    assert [first, retry] = Scripted.requests(provider)
    {result.entries, evidence(first), evidence(retry)}
  end

  defp evidence(req) do
    for entry <- req.entries,
        entry.payload["source"] == "source_memory",
        into: "",
        do: entry.payload["text"]
  end

  defp assert_verified(entries, namespace, outcomes) do
    receipts =
      for %{type: :extension_state, payload: %{"namespace" => ^namespace, "value" => value}} <-
            entries,
          do: value

    assert Enum.map(receipts, & &1["outcome"]) == outcomes

    for receipt <- receipts do
      dispatch =
        Enum.find(entries, &(&1.type == :request and &1.payload["id"] == receipt["request_id"]))

      assert SourceMemory.delivered?(receipt, dispatch.payload) ==
               (receipt["outcome"] != "not_found")
    end
  end
end
