defmodule LemieuxArcana.Stdio do
  @moduledoc false
  alias Lemieux.MCP.Protocol
  alias LemieuxArcana.MCP

  @limit 65_536
  @concurrency 4

  @spec run(state :: MCP.t(), device :: pid()) :: :ok
  def run(state, device) do
    {:ok, tasks} = Task.Supervisor.start_link()

    try do
      loop(%{device: device, tasks: tasks, state: state, active: %{}, next: read(device)})
    after
      Supervisor.stop(tasks)
    end
  end

  # One outstanding read provides backpressure while allowing cancellation,
  # pings and out-of-order replies during a slow database call.
  defp read(device) do
    token = make_ref()

    send(
      device,
      {:io_request, self(), token, {:get_until, :latin1, ~c"", __MODULE__, :frame, []}}
    )

    token
  end

  # Bound the frame *as it arrives*, discard the rest through the next
  # newline and leave the following JSON-RPC request intact.
  @doc false
  @spec frame(term(), [byte()] | :eof) :: tuple()
  def frame([], chars), do: frame({0, []}, chars)
  def frame({0, []}, :eof), do: {:done, :eof, []}
  def frame(acc, :eof), do: finish(acc, [])
  def frame(acc, []), do: {:more, acc}
  def frame(acc, [10 | rest]), do: finish(acc, rest)
  def frame(:oversize, [_ | rest]), do: frame(:oversize, rest)
  def frame({@limit, _}, [_ | rest]), do: frame(:oversize, rest)
  def frame({size, acc}, [char | rest]), do: frame({size + 1, [char | acc]}, rest)

  defp finish(:oversize, rest), do: {:done, :oversize, rest}

  defp finish({_, acc}, rest),
    do: {:done, {:line, :erlang.list_to_binary(Enum.reverse(acc))}, rest}

  defp loop(%{next: nil, active: active}) when map_size(active) == 0, do: :ok

  defp loop(%{next: next, active: active} = server) do
    receive do
      {:io_reply, ^next, :eof} ->
        loop(%{server | next: nil})

      {:io_reply, ^next, {:error, _}} ->
        :ok

      {:io_reply, ^next, frame} ->
        server = consume(server, frame)
        loop(%{server | next: read(server.device)})

      {ref, response} when is_map_key(active, ref) ->
        Process.demonitor(ref, [:flush])
        server |> finish_call(ref, response) |> loop()

      {:DOWN, ref, :process, _, _} when is_map_key(active, ref) ->
        {id, _} = active[ref]
        server |> finish_call(ref, Protocol.error_response(id, -32603, "Lookup failed")) |> loop()
    end
  end

  defp finish_call(server, ref, response) do
    respond(%{server | active: Map.delete(server.active, ref)}, response)
  end

  defp consume(server, :oversize),
    do: respond(server, Protocol.error_response(nil, -32600, "Frame too large"))

  defp consume(server, {:line, bytes}) do
    case JSON.decode(bytes) do
      {:ok, msg} ->
        {action, state} = MCP.handle(msg, server.state)
        respond(%{server | state: state}, action)

      _ ->
        respond(server, Protocol.error_response(nil, -32700, "Parse error"))
    end
  end

  defp respond(server, nil), do: server

  defp respond(server, {:cancel, id}) do
    case pending(server, id) do
      nil ->
        server

      {ref, {_, task}} ->
        Task.shutdown(task, :brutal_kill)
        %{server | active: Map.delete(server.active, ref)}
    end
  end

  defp respond(server, {:call, id, work}) do
    cond do
      pending(server, id) ->
        respond(server, Protocol.error_response(id, -32600, "Duplicate id"))

      map_size(server.active) >= @concurrency ->
        respond(server, Protocol.error_response(id, -32000, "Server busy"))

      true ->
        task = Task.Supervisor.async_nolink(server.tasks, work)
        %{server | active: Map.put(server.active, task.ref, {id, task})}
    end
  end

  defp respond(server, response) do
    :ok = IO.binwrite(server.device, [JSON.encode!(response), "\n"])
    server
  end

  defp pending(server, id), do: Enum.find(server.active, fn {_, {key, _}} -> key == id end)
end
