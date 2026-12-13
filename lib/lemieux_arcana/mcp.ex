defmodule LemieuxArcana.MCP do
  @moduledoc """
  A read-only MCP server over a trusted stdio pipe.

  Bind the principal and knowledge configuration before serving. All calls
  on a pipe share that grant. Request metadata never determines identity,
  collections, model, database or credentials.
  """
  alias Lemieux.Extensions.Knowledge
  alias Lemieux.MCP.Protocol
  alias Lemieux.Tool
  alias LemieuxArcana.Stdio

  @derive {Inspect, only: [:phase]}
  defstruct [:tools, :context, phase: :new]
  @type t :: %__MODULE__{}
  @type action :: nil | map() | {:cancel, term()} | {:call, term(), (-> map())}
  @version_key "io.modelcontextprotocol/protocolVersion"
  @info_key "io.modelcontextprotocol/serverInfo"
  @server %{"name" => "lemieux_arcana", "version" => Mix.Project.config()[:version]}
  @capabilities %{"tools" => %{}}

  @doc "Prepare the two tools under a fixed, host-provided grant."
  @spec new(config :: map(), context :: map()) :: t()
  def new(%{retrieval: mode} = config, context) when mode in [:tool, :both] and is_map(context) do
    %__MODULE__{tools: Knowledge.tools(config), context: context}
  end

  @doc "Serve one connection until EOF. Only protocol replies go to the device."
  @spec serve(state :: t(), device :: pid()) :: :ok
  def serve(state, device \\ Process.group_leader()), do: Stdio.run(state, device)

  @doc false
  @spec handle(message :: term(), state :: t()) :: {action(), t()}
  def handle(%{"jsonrpc" => "2.0", "method" => method} = msg, state)
      when is_binary(method) and not is_map_key(msg, "id") do
    notification(method, msg["params"], state)
  end

  def handle(%{"jsonrpc" => "2.0", "method" => method, "id" => id} = msg, state)
      when (is_binary(id) or is_integer(id)) and is_binary(method) do
    params = Map.get(msg, "params", %{})

    if is_map(params),
      do: route(method, id, params, state),
      else: {invalid_params(id), state}
  end

  def handle(_, state), do: {Protocol.error_response(nil, -32600, "Invalid request"), state}

  defp notification("notifications/initialized", _, %{phase: :initializing} = state),
    do: {nil, %{state | phase: :ready}}

  defp notification("notifications/cancelled", %{"requestId" => id}, state),
    do: {{:cancel, id}, state}

  defp notification(_, _, state), do: {nil, state}

  defp route("initialize", id, %{"protocolVersion" => v}, %{phase: :new} = state)
       when is_binary(v) do
    result = %{
      "protocolVersion" => Protocol.newest_legacy_version(),
      "serverInfo" => @server,
      "capabilities" => @capabilities
    }

    {Protocol.response(id, result), %{state | phase: :initializing}}
  end

  defp route(method, id, params, state) do
    meta = Map.get(params, "_meta", %{})
    version = if is_map(meta), do: meta[@version_key]

    cond do
      not is_map(meta) ->
        {invalid_params(id), state}

      version == Protocol.modern_version() ->
        {dispatch(method, params, state, id, :modern), state}

      is_nil(version) and state.phase == :ready ->
        {dispatch(method, params, state, id, :legacy), state}

      true ->
        error = Protocol.error_response(id, -32022, "Unsupported protocol version")
        data = %{"supported" => [Protocol.modern_version()]}
        data = if is_binary(version), do: Map.put(data, "requested", version), else: data
        {put_in(error, ["error", "data"], data), state}
    end
  end

  defp dispatch("server/discover", _, _, id, :modern) do
    reply(id, :modern, %{
      "supportedVersions" => [Protocol.modern_version()],
      "capabilities" => @capabilities,
      "_meta" => %{@info_key => @server}
    })
  end

  defp dispatch("ping", _, _, id, era), do: reply(id, era, %{})

  defp dispatch("tools/list", _, state, id, era) do
    tools =
      for tool <- state.tools do
        %{
          "name" => Tool.name(tool),
          "description" => Tool.description(tool),
          "inputSchema" => Tool.schema(tool),
          "annotations" => %{"readOnlyHint" => true}
        }
      end

    reply(id, era, %{"tools" => tools})
  end

  defp dispatch("tools/call", params, state, id, era) do
    with %{"name" => name, "arguments" => args} when is_map(args) <- params,
         tool when not is_nil(tool) <- Enum.find(state.tools, &(Tool.name(&1) == name)) do
      {:call, id, fn -> reply(id, era, execute(tool, args, state.context)) end}
    else
      _ -> invalid_params(id)
    end
  end

  defp dispatch(_, _, _, id, _), do: Protocol.error_response(id, -32601, "Method not found")
  defp invalid_params(id), do: Protocol.error_response(id, -32602, "Invalid parameters")

  defp execute(tool, args, context) do
    case Knowledge.call(tool, args, context) do
      {:ok, payload} ->
        JSON.encode!(payload) |> content(false) |> Map.put("structuredContent", payload)

      {:error, reason} ->
        content("Knowledge unavailable (#{reason}).", true)
    end
  end

  defp content(text, failed?),
    do: %{
      "content" => [%{"type" => "text", "text" => text}],
      "isError" => failed?,
      "_meta" => %{"evidence_origin" => "derived"}
    }

  defp reply(id, :modern, result),
    do: Protocol.response(id, Map.put(result, "resultType", "complete"))

  defp reply(id, :legacy, result), do: Protocol.response(id, result)
end
