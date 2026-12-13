defmodule LemieuxArcana.ReleaseTest do
  use ExUnit.Case, async: true
  alias Lemieux.Extensions.SourceMemory.Index
  alias Lemieux.Providers.Scripted
  alias Lemieux.Store
  alias LemieuxArcana.TestRepo

  @moduletag :tmp_dir
  @moduletag :postgres
  @moduletag :release

  @tag timeout: :timer.minutes(2)
  test "packaged ingestion and vector search use the selected local encoder", c do
    source = Path.join(c.tmp_dir, "guide.md")
    document = "Allow seven retries."
    File.write!(source, document)
    id = Ecto.UUID.generate()
    bin = System.fetch_env!("LEMIEUX_ARCANA_EXECUTABLE")

    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false, packet: :line])

    {:ok, port} = :inet.port(listener)

    env = [
      {"LEMIEUX_ARCANA_DATABASE_URL", System.fetch_env!("LEMIEUX_ARCANA_TEST_URL")},
      {"LEMIEUX_ARCANA_COLLECTION", id},
      {"LEMIEUX_ARCANA_MODEL", "all-minilm:22m"},
      {"LEMIEUX_ARCANA_MODE", "vector"},
      {"LEMIEUX_ARCANA_PORT", Integer.to_string(port)}
    ]

    tasks = Task.async(fn -> for _ <- 1..2, do: encode_once(listener) end)
    assert {output, 0} = System.cmd(bin, ["ingest", "guide", source], env: env)
    assert %{"document_id" => doc_id, "chunks" => 1} = JSON.decode!(output)
    assert {reply, 0} = System.cmd(bin, ["search", "how often"], env: env)

    assert %{"matches" => [%{"document_id" => ^doc_id, "excerpt" => ^document}]} =
             JSON.decode!(reply)

    assert [[^document], ["how often"]] = Task.await(tasks)
    :ok = :gen_tcp.close(listener)
  end

  test "the release refuses incompatible vector dimensions before contacting an encoder" do
    url = System.fetch_env!("LEMIEUX_ARCANA_TEST_URL")

    env = [
      {"LEMIEUX_ARCANA_DATABASE_URL", url},
      {"LEMIEUX_ARCANA_COLLECTION", "example"},
      {"LEMIEUX_ARCANA_MODEL", "nomic-embed-text:v1.5"},
      {"LEMIEUX_ARCANA_MODE", "hybrid"},
      {"LEMIEUX_ARCANA_PORT", "1"}
    ]

    {report, code} =
      System.cmd(System.fetch_env!("LEMIEUX_ARCANA_EXECUTABLE"), ["search", "sample"],
        env: env,
        stderr_to_stdout: true
      )

    assert code != 0
    assert report =~ "dimensions"
    refute String.contains?(report, url)
  end

  @tag capture_log: true
  @tag timeout: :timer.minutes(2)
  test "the development client launches the release and consumes a scoped search and exact fetch",
       c do
    start_supervised!({Lemieux.Supervisor, name: __MODULE__})
    id = Ecto.UUID.generate()

    for {collection, text} <- [
          {id, "Queue jitter on résumé."},
          {"other-" <> id, "Queue private."}
        ] do
      assert {:ok, _} =
               Arcana.ingest(text,
                 repo: TestRepo,
                 collection: collection,
                 source_id: "guide",
                 graph: false
               )
    end

    # Store an environment reference, never the database secret, in the
    # transcript. The server runs in a different working directory.
    server = %{
      "name" => "handbook",
      "transport" => "stdio",
      "command" => Path.expand(System.fetch_env!("LEMIEUX_ARCANA_EXECUTABLE")),
      "args" => ["serve"],
      "env" => %{
        "LEMIEUX_ARCANA_DATABASE_URL" => "${LEMIEUX_ARCANA_TEST_URL}",
        "LEMIEUX_ARCANA_MODE" => "keyword",
        "LEMIEUX_ARCANA_COLLECTION" => id
      }
    }

    fetch = fn req ->
      last = Enum.find(req.entries, &(&1.type == :tool_result))

      case last.payload["structured_content"] do
        %{"matches" => [row]} ->
          Scripted.tool_call(
            "fetch",
            "handbook__knowledge_fetch",
            Map.take(row, ["key", "revision"])
          )

        _ ->
          Scripted.complete("no match")
      end
    end

    provider =
      Scripted.new([
        Scripted.tool_call("search", "handbook__knowledge_search", %{"query" => "queue"}),
        fetch,
        Scripted.complete("ok")
      ])

    assert {:ok, result} =
             Lemieux.run("look up queue settings",
               supervisor: __MODULE__,
               store: Store.JSONL.new(c.tmp_dir),
               cwd: c.tmp_dir,
               model: "test:scripted",
               provider: provider,
               mcp_servers: [server],
               tools: []
             )

    assert result.stop_reason == :stop
    results = Enum.filter(result.entries, &(&1.type == :tool_result))
    assert length(results) == 2

    for result <- results do
      refute result.payload["error"]
      assert result.payload["output"] =~ "jitter on résumé"
      refute result.payload["output"] =~ "private"
      refute Index.eligible?(result)
    end

    secret = System.fetch_env!("LEMIEUX_ARCANA_TEST_URL")
    refute Enum.any?(result.entries, &String.contains?(Lemieux.Entry.encode!(&1), secret))
  end

  @tag timeout: :timer.minutes(2)
  test "a clean Hex 1.4.0 application gets a pinned passage without linking Arcana" do
    id = Ecto.UUID.generate()
    text = String.duplicate("Review the queue. ", 20) <> "Allow seven attempts."

    for {collection, body} <- [{id, text}, {"other-" <> id, "Queue private."}] do
      assert {:ok, _} =
               Arcana.ingest(body,
                 repo: TestRepo,
                 collection: collection,
                 source_id: "playbook",
                 graph: false
               )
    end

    client = Path.expand("../examples/lemieux_1_4", __DIR__)
    secret = System.fetch_env!("LEMIEUX_ARCANA_TEST_URL")

    env = [
      {"MIX_ENV", "test"},
      {"HANDBOOK_BIN", Path.expand(System.fetch_env!("LEMIEUX_ARCANA_EXECUTABLE"))},
      {"HANDBOOK_SECRET", secret},
      {"HANDBOOK_COLLECTION", id}
    ]

    run = fn query ->
      {output, 0} =
        System.cmd("mix", ["run", "--no-compile", "handbook.exs", query], cd: client, env: env)

      refute String.contains?(output, secret)
      refute String.contains?(output, "private")
      JSON.decode!(output)
    end

    assert %{
             "lemieux" => "1.4.0",
             "passage" => %{
               "locator" => "playbook · chunk 1",
               "excerpt" => ^text,
               "revision" => revision
             }
           } = run.("queue")

    assert revision =~ ~r/\A[a-f0-9]{64}\z/

    assert %{"lemieux" => "1.4.0", "passage" => nil} = run.("zoology")
  end

  # The two separate release processes must agree on the dimensions and
  # use the loopback server selected by the operator. No model in CI.
  defp encode_once(listener) do
    {:ok, socket} = :gen_tcp.accept(listener, 60_000)
    {:ok, "POST /v1/embeddings HTTP/1.1\r\n"} = :gen_tcp.recv(socket, 0, 10_000)

    headers =
      Stream.repeatedly(fn ->
        {:ok, line} = :gen_tcp.recv(socket, 0, 10_000)
        line
      end)
      |> Stream.take(64)
      |> Enum.take_while(&(&1 != "\r\n"))
      |> Enum.join()

    [_, size] = Regex.run(~r/content-length: (\d+)/i, headers)
    :ok = :inet.setopts(socket, packet: :raw)
    {:ok, body} = :gen_tcp.recv(socket, String.to_integer(size), 10_000)
    %{"model" => "all-minilm:22m", "input" => texts} = JSON.decode!(body)
    row = %{index: 0, embedding: [1.0 | List.duplicate(0.0, 383)]}
    payload = JSON.encode!(%{data: [row]})

    :ok =
      :gen_tcp.send(socket, [
        "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\nconnection: close\r\n",
        "content-length: #{byte_size(payload)}\r\n\r\n",
        payload
      ])

    :ok = :gen_tcp.close(socket)
    texts
  end
end
