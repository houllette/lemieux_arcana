defmodule LemieuxArcanaClient do
  @moduledoc """
  Add cited passages before model dispatch using a personal Arcana MCP
  server. The host owns the connection, database credentials and approval
  policy. This extension starts nothing and sees only the already-offered
  search and fetch tools. Installation alone never grants automatic access.

  Use the post-1.4 Lemieux retrieval API. The client can be packaged with
  1.4's build tools, but activation requires the newer host.
  """
  @behaviour Lemieux.Extension
  import Kernel, except: [apply: 2]
  alias Lemieux.{Contract, Harness, Tool}
  alias Lemieux.Extensions.SourceMemory
  alias Lemieux.MCP.{Client, RemoteTool}

  @namespace "arcana.knowledge"
  @keys ~w(server automatic epoch max_results max_bytes timeout_ms)

  @impl true
  def init(config: %{"automatic" => true, "server" => server, "epoch" => epoch} = grant)
      when is_binary(server) and is_binary(epoch) and byte_size(epoch) in 1..128 do
    count = Map.get(grant, "max_results", 2)
    bytes = Map.get(grant, "max_bytes", 8192)
    timeout = Map.get(grant, "timeout_ms", 2500)

    with true <- Map.keys(grant) -- @keys == [],
         true <- String.valid?(epoch) and String.trim(epoch) != "",
         true <- Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9_.-]{0,127}\z/, server),
         true <- count in 1..8 and bytes in 1..65_536 and timeout in 1..10_000,
         {:module, retrieval} <- Code.ensure_loaded(Lemieux.Extensions.Retrieval) do
      {:ok,
       %{
         server: server,
         epoch: epoch,
         count: count,
         bytes: bytes,
         timeout: timeout,
         retrieval: retrieval
       }}
    else
      {:error, _} ->
        {:error, "Automatic Arcana lookup needs a Lemieux host with knowledge retrieval."}

      _ ->
        {:error, "Check the Arcana server, epoch and retrieval limits."}
    end
  end

  def init(_),
    do:
      {:error,
       "Select a personal Arcana server, set an epoch and explicitly grant automatic lookup."}

  @impl true
  def describe(grant),
    do: %{"server" => grant.server, "automatic" => true, "max_results" => grant.count}

  @impl true
  def apply(harness, grant) do
    case Enum.find(harness.mcp_servers || [], &(&1["name"] == grant.server)) do
      %{"source" => "personal", "transport" => "stdio", "command" => command}
      when is_binary(command) ->
        if Path.type(command) == :absolute do
          Harness.append_hooks(harness, prepare_next_turn: &prepare(&1, &2, grant))
        else
          unavailable(harness)
        end

      _ ->
        unavailable(harness)
    end
  end

  defp unavailable(harness) do
    notice =
      "Automatic Arcana lookup needs a personal stdio MCP server with an absolute executable path."

    %{harness | notices: harness.notices ++ [notice]}
  end

  defp prepare(request, ctx, grant) do
    with true <- grant.retrieval.ordinary_turn?(ctx),
         {:ok, search} <- offered(request.tools, grant.server, "knowledge_search"),
         {:ok, fetch} <- offered(request.tools, grant.server, "knowledge_fetch"),
         true <- search.client == fetch.client do
      scope = Contract.digest(%{"server" => grant.server, "epoch" => grant.epoch})

      SourceMemory.prepare(request, ctx,
        namespace: @namespace,
        max_bytes: grant.bytes,
        timeout_ms: grant.timeout,
        select: fn trigger, context -> select(trigger, context, search, grant) end,
        authorize: fn _ -> {:ok, scope, grant.epoch, nil} end,
        lookup: fn ^scope, keys, nil -> lookup(fetch, keys, scope, ctx, grant) end
      )
    else
      _ -> {:ok, request}
    end
  end

  defp offered(tools, server, name) do
    case for(
           tool <- tools,
           %RemoteTool{
             server: ^server,
             name: ^name,
             client: pid,
             server_info: %{"name" => "lemieux_arcana"}
           } = offered <- [Tool.descriptor(tool).executor],
           is_pid(pid),
           do: offered
         ) do
      [tool] -> {:ok, tool}
      _ -> :skip
    end
  end

  # Keep the remote revision and key together in the receipt. The local
  # revision covers the full evidence independently. A retry must re-read
  # that exact remote pin and satisfy both checks, even after reconnection.
  defp select(trigger, ctx, tool, grant) do
    with {:ok, query} <- grant.retrieval.query(trigger, ctx),
         args = %{"query" => query},
         true <- grant.retrieval.permitted?(tool, args, ctx) do
      if ctx[:retry] do
        grant.retrieval.previous(ctx, @namespace)
      else
        search(tool, args, grant.count)
      end
    else
      false -> :deny
      _ -> :skip
    end
  end

  defp search(tool, args, limit) do
    with {:ok, %{structured_content: %{"matches" => matches}}} when is_list(matches) <-
           call(tool, args),
         [_ | _] = rows <- Enum.take(matches, limit),
         keys = Enum.map(rows, &pin/1),
         false <- nil in keys do
      {:ok, keys}
    else
      _ -> :skip
    end
  end

  defp pin(%{"key" => key, "revision" => rev})
       when is_binary(key) and byte_size(key) in 1..192 and is_binary(rev) do
    if Regex.match?(~r/\A[a-f0-9]{64}\z/, rev), do: rev <> key
  end

  defp pin(_), do: nil

  defp lookup(tool, keys, scope, ctx, grant) do
    Enum.reduce_while(keys, {:ok, []}, fn key, {:ok, rows} ->
      case passage(tool, key, scope, ctx, grant) do
        {:ok, row} -> {:cont, {:ok, rows ++ [row]}}
        failure -> {:halt, failure}
      end
    end)
  end

  defp passage(tool, <<revision::binary-size(64), id::binary>> = key, scope, ctx, grant) do
    args = %{"key" => id, "revision" => revision}

    with true <- grant.retrieval.permitted?(tool, args, ctx),
         {:ok,
          %{structured_content: %{"passage" => %{"key" => ^id, "revision" => ^revision} = remote}}} <-
           call(tool, args) do
      row =
        Map.merge(Map.take(remote, ~w(document_id locator excerpt)), %{
          "kind" => "passage",
          "scope" => scope,
          "key" => key
        })

      {:ok, Map.put(row, "revision", Contract.digest(row))}
    else
      false -> {:error, :unauthorized}
      _ -> {:error, :stale}
    end
  end

  defp passage(_, _, _, _, _), do: {:error, :stale}

  # Never answer an input challenge in the background.
  defp call(tool, args), do: Client.call_tool(tool.client, tool.name, args)
end
