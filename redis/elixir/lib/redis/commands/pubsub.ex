defmodule Redis.Commands.PubSub do
  @moduledoc "SUBSCRIBE, UNSUBSCRIBE and PUBLISH."

  alias Redis.{Args, Commands, Resp}

  @doc "One confirmation per channel, all sent back together."
  def subscribe(state, pid, args) do
    channels = Enum.drop(args, 1)
    if channels == [], do: raise(Redis.WrongArity)

    {state, confirmations} =
      Enum.reduce(channels, {state, []}, fn channel, {acc, replies} ->
        client = Commands.client(acc, pid)

        client =
          if channel in client.channels,
            do: client,
            else: %{client | channels: client.channels ++ [channel]}

        subscribers =
          Map.update(acc.channels, channel, [pid], fn pids ->
            if pid in pids, do: pids, else: pids ++ [pid]
          end)

        acc = Commands.put_client(%{acc | channels: subscribers}, pid, client)
        {acc, [confirmation("subscribe", channel, length(client.channels)) | replies]}
      end)

    {:reply, IO.iodata_to_binary(Enum.reverse(confirmations)), state}
  end

  def unsubscribe(state, pid, args) do
    # With no channels named, it means every channel we're in.
    channels =
      if length(args) > 1,
        do: Enum.drop(args, 1),
        else: Commands.client(state, pid).channels

    if channels == [] do
      {:reply, Resp.array([Resp.bulk("unsubscribe"), Resp.null_bulk(), Resp.integer(0)]), state}
    else
      {state, confirmations} =
        Enum.reduce(channels, {state, []}, fn channel, {acc, replies} ->
          acc = leave(acc, pid, channel)
          count = length(Commands.client(acc, pid).channels)
          {acc, [confirmation("unsubscribe", channel, count) | replies]}
        end)

      {:reply, IO.iodata_to_binary(Enum.reverse(confirmations)), state}
    end
  end

  def publish(state, _pid, args) do
    channel = Args.at(args, 1)
    message = Resp.bulk_array(["message", channel, Args.at(args, 2)])
    listeners = Map.get(state.channels, channel, [])
    Enum.each(listeners, &Commands.deliver(state, &1, message))
    {:reply, Resp.integer(length(listeners)), state}
  end

  @doc "Drops a disconnected client from every channel."
  def forget(state, pid) do
    subscribers =
      state.channels
      |> Enum.map(fn {channel, pids} -> {channel, List.delete(pids, pid)} end)
      |> Enum.reject(fn {_channel, pids} -> pids == [] end)
      |> Map.new()

    %{state | channels: subscribers}
  end

  defp leave(state, pid, channel) do
    client = Commands.client(state, pid)
    state = Commands.put_client(state, pid, %{client | channels: List.delete(client.channels, channel)})

    subscribers =
      case Map.fetch(state.channels, channel) do
        :error ->
          state.channels

        {:ok, pids} ->
          case List.delete(pids, pid) do
            [] -> Map.delete(state.channels, channel)
            remaining -> Map.put(state.channels, channel, remaining)
          end
      end

    %{state | channels: subscribers}
  end

  defp confirmation(kind, channel, count),
    do: Resp.array([Resp.bulk(kind), Resp.bulk(channel), Resp.integer(count)])
end
