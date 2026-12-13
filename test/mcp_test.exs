defmodule LemieuxArcana.MCPTest do
  use ExUnit.Case, async: true

  alias Lemieux.Extensions.Knowledge
  alias Lemieux.MCP.Protocol
  alias LemieuxArcana.MCP

  defmodule Source do
    @behaviour Knowledge.Source
    @impl true
    def search(_, "broken", _), do: raise("backend details")
    def search(_, "slow", _), do: Process.sleep(60_000)
    def search(_, _, _), do: {:ok, [row()]}
    @impl true
    def fetch(_, ["cited"]), do: {:ok, [row()]}
    def fetch(_, _), do: {:ok, []}
    defp row, do: %{key: "cited", document_id: "id", locator: "manual, §2", excerpt: "Équipe 日本語"}
  end

  setup do
    {:ok, config} =
      Knowledge.init(
        source: {Source, nil},
        scope: "team",
        epoch: "v1",
        authorize: fn
          %{authenticated: true} -> :allow
          _ -> :deny
        end
      )

    %{state: MCP.new(config, %{authenticated: true}), denied: MCP.new(config, %{})}
  end

  test "modern discovery and scoped tool calls round-trip through Lemieux's client protocol", c do
    discovery = request(c.state, :modern, "server/discover")

    assert %{
             "supportedVersions" => ["2026-07-28"],
             "resultType" => "complete",
             "capabilities" => %{"tools" => %{}}
           } = discovery["result"]

    assert {:ok, tools, nil} = Protocol.tools(request(c.state, :modern, "tools/list")["result"])
    assert Enum.sort(Enum.map(tools, & &1.name)) == ~w(knowledge_fetch knowledge_search)
    assert Enum.all?(tools, & &1.annotations["readOnlyHint"])
    assert {:ok, result} = call(c.state, "knowledge_search", %{"query" => "prompt"})
    assert result.metadata["evidence_origin"] == "derived"
    assert [%{"key" => "cited"} = row] = result.structured_content["matches"]
    assert {:ok, fetch} = call(c.state, "knowledge_fetch", Map.take(row, ~w(key revision)))
    assert fetch.model_text =~ "Équipe 日本語"
  end

  test "legacy clients initialize before tools are available", c do
    assert request(c.state, :legacy, "tools/list")["error"]
    init = Protocol.request(:legacy, "initialize", %{"protocolVersion" => "2025-11-25"}, id: 7)

    assert {%{"result" => %{"protocolVersion" => "2025-11-25"}}, state} =
             MCP.handle(init, c.state)

    assert request(state, :legacy, "tools/list")["error"]
    assert {nil, ready} = MCP.handle(Protocol.notification("notifications/initialized"), state)
    assert %{"tools" => [_, _]} = list = request(ready, :legacy, "tools/list")["result"]
    refute list["resultType"]
    assert {:ok, result} = call(ready, "knowledge_search", %{"query" => "x"}, :legacy)
    assert result.model_text =~ "cited"
  end

  test "bad messages and backend failures never echo arbitrary data", c do
    assert {%{"error" => %{"code" => -32600}}, _} = MCP.handle([], c.state)
    unsupported = Protocol.request(:modern, "server/discover", %{}, id: 1, version: "2099-01-01")
    assert {%{"error" => error}, _} = MCP.handle(unsupported, c.state)
    assert {:modern, ["2026-07-28"]} = Protocol.classify(error)
    assert %{"code" => -32601} = request(c.state, :modern, "sampling/createMessage")["error"]

    assert %{"code" => -32602} =
             request(c.state, :modern, "tools/call", %{"name" => "ingest"})["error"]

    for {state, args, reason} <- [
          {c.state, %{"query" => "broken"}, "unavailable"},
          {c.state, %{"query" => "x", "collection" => "all"}, "invalid_query"},
          {c.denied, %{"query" => "x"}, "unauthorized"}
        ] do
      assert {:error, result} = call(state, "knowledge_search", args)
      assert result.model_text =~ reason
      refute result.model_text =~ "backend details"
    end
  end

  test "the stdio loop recovers from malformed frames, handles UTF-8 and drains at EOF", c do
    msg =
      Protocol.request(
        :modern,
        "tools/call",
        %{"name" => "knowledge_search", "arguments" => %{"query" => "équipe"}},
        id: "a"
      )

    input = ["{\n", String.duplicate("!", 65537), "\n", JSON.encode!(msg), "\n"]
    {:ok, io} = StringIO.open(IO.iodata_to_binary(input), encoding: :latin1)
    assert :ok = MCP.serve(c.state, io)
    {:ok, {_, out}} = StringIO.close(io)

    assert [bad, large, result] =
             out |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1)

    assert bad["error"]["code"] == -32700
    assert large["error"]["code"] == -32600
    assert result["id"] == "a"
    assert hd(result["result"]["structuredContent"]["matches"])["excerpt"] == "Équipe 日本語"
  end

  test "a cancelled request produces no response and leaves the connection usable", c do
    msg =
      Protocol.request(
        :modern,
        "tools/call",
        %{"name" => "knowledge_search", "arguments" => %{"query" => "slow"}},
        id: 1
      )

    cancel = Protocol.notification("notifications/cancelled", %{"requestId" => 1})
    ping = Protocol.request(:modern, "ping", %{}, id: 2)
    input = Enum.map_join([msg, cancel, ping], "", &(JSON.encode!(&1) <> "\n"))
    {:ok, io} = StringIO.open(input, encoding: :latin1)
    assert :ok = MCP.serve(c.state, io)
    {:ok, {_, out}} = StringIO.close(io)
    assert %{"id" => 2, "result" => _} = JSON.decode!(out)
  end

  defp call(state, name, args, era \\ :modern) do
    %{"result" => result} =
      request(state, era, "tools/call", %{"name" => name, "arguments" => args})

    Protocol.output(result)
  end

  defp request(state, era, method, params \\ %{}) do
    message = Protocol.request(era, method, params, id: 7)

    case MCP.handle(message, state) do
      {{:call, 7, work}, _} -> work.()
      {result, _} -> result
    end
  end
end
