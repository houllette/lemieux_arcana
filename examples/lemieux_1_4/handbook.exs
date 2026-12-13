# Run against the released Hex client. Only the separate server needs
# the extension, a database driver or the newer knowledge API.
alias Lemieux.Providers.Scripted
alias Lemieux.Store.Memory

Logger.configure(level: :warning)

if Enum.any?([Arcana, Ecto, Lemieux.Extensions.Knowledge], &Code.ensure_loaded?/1),
  do: raise("Run this example in the standalone Hex client project")

[query] = System.argv()

server = %{
  "name" => "handbook",
  "transport" => "stdio",
  "command" => System.fetch_env!("HANDBOOK_BIN"),
  "args" => ["serve"],
  "env" => %{
    "LEMIEUX_ARCANA_DATABASE_URL" => "${HANDBOOK_SECRET}",
    "LEMIEUX_ARCANA_COLLECTION" => System.get_env("HANDBOOK_COLLECTION", "handbook"),
    "LEMIEUX_ARCANA_MODE" => "keyword"
  }
}

# A scripted provider lets anyone run this example without a model key.
# The fetch arguments come from the actual search result.
fetch = fn request ->
  result = Enum.find(request.entries, &(&1.type == :tool_result))

  case result && result.payload["structured_content"] do
    %{"matches" => [row | _]} ->
      pin = Map.take(row, ~w(key revision))
      Scripted.tool_call("read", "handbook__knowledge_fetch", pin)

    _ ->
      Scripted.complete("No match.")
  end
end

provider =
  Scripted.new([
    Scripted.tool_call("search", "handbook__knowledge_search", %{"query" => query}),
    fetch,
    Scripted.complete("Done.")
  ])

{:ok, supervisor} = Lemieux.Supervisor.start_link(name: Handbook)
{:ok, store} = Memory.new()

try do
  {:ok, %{stop_reason: :stop} = result} =
    Lemieux.run(query,
      supervisor: Handbook,
      store: store,
      model: "test:scripted",
      provider: provider,
      tools: [],
      mcp_servers: [server]
    )

  secret = System.fetch_env!("HANDBOOK_SECRET")

  if Enum.any?(result.entries, &String.contains?(Lemieux.Entry.encode!(&1), secret)),
    do: raise("The database URL reached the transcript")

  # Read only what the provider actually received.
  request = List.last(Scripted.requests(provider))
  replies = for e <- request.entries, e.type == :tool_result, do: e.payload["structured_content"]

  passage =
    case replies do
      [%{"matches" => []}] ->
        nil

      [%{"matches" => [row | _]}, %{"passage" => full}] ->
        fields = ~w(key revision document_id locator)

        %{"key" => _, "revision" => _, "document_id" => _, "locator" => _} =
          pin = Map.take(row, fields)

        ^pin = Map.take(full, fields)
        full

      _ ->
        raise "Search or fetch failed. Check the server and reader configuration."
    end

  IO.puts(JSON.encode!(%{lemieux: to_string(Application.spec(:lemieux, :vsn)), passage: passage}))
after
  :ok = Memory.close(store)
  Supervisor.stop(supervisor)
end
