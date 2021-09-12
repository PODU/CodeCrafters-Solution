defmodule Redis.Blocking do
  @moduledoc """
  Clients blocked in BLPOP, XREAD BLOCK or WAIT. Their GenServer reply is
  deferred: after every command the store retries each waiter, longest-waiting
  first, and a timer message ends the wait with the timeout reply.

  A spec is `{:blpop, keys}`, `{:xread, keys, after_ids}` or `{:wait, target, wanted}`.
  """

  alias Redis.{Commands, Replication, Resp}
  alias Redis.Commands.{Lists, Streams}

  @doc "Parks a client. A zero timeout means one look, already taken: time out now."
  def add(state, pid, from, spec, 0) do
    finish(state, %{pid: pid, from: from, timer: nil}, timeout_reply(state, spec))
    state
  end

  def add(state, pid, from, spec, timeout) do
    id = state.next_waiter

    timer =
      if timeout == :infinity,
        do: nil,
        else: Process.send_after(self(), {:waiter_timeout, id}, timeout)

    waiter = %{id: id, pid: pid, from: from, spec: spec, timer: timer}
    %{state | waiters: state.waiters ++ [waiter], next_waiter: id + 1}
  end

  @doc "Retries every waiter, in the order they started waiting."
  def serve(%{waiters: []} = state), do: state

  def serve(state) do
    {kept, state} =
      Enum.reduce(state.waiters, {[], state}, fn waiter, {kept, acc} ->
        case attempt(acc, waiter.spec) do
          :pending ->
            {[waiter | kept], acc}

          {:done, reply, acc} ->
            finish(acc, waiter, reply)
            {kept, acc}
        end
      end)

    %{state | waiters: Enum.reverse(kept)}
  end

  @doc "A waiter's timer went off."
  def timed_out(state, id) do
    case Enum.split_with(state.waiters, &(&1.id == id)) do
      {[waiter], others} ->
        finish(state, %{waiter | timer: nil}, timeout_reply(state, waiter.spec))
        %{state | waiters: others}

      _ ->
        state
    end
  end

  @doc "Drops the waiters of a disconnected client."
  def forget(state, pid) do
    {gone, kept} = Enum.split_with(state.waiters, &(&1.pid == pid))
    Enum.each(gone, fn waiter -> if waiter.timer, do: Process.cancel_timer(waiter.timer) end)
    %{state | waiters: kept}
  end

  def timeout_reply(_state, {:blpop, _keys}), do: Resp.null_array()
  def timeout_reply(_state, {:xread, _keys, _after_ids}), do: Resp.null_array()

  def timeout_reply(state, {:wait, target, _wanted}),
    do: Resp.integer(Replication.caught_up(state, target))

  defp attempt(state, spec) do
    try_spec(state, spec)
  rescue
    e in Redis.CommandError -> {:done, Resp.error(e.message), state}
  end

  defp try_spec(state, {:blpop, keys}) do
    case Lists.try_pop(state, keys) do
      {:ok, reply, state} -> {:done, reply, state}
      :none -> :pending
    end
  end

  defp try_spec(state, {:xread, keys, after_ids}) do
    case Streams.new_entries(state, keys, after_ids) do
      [] -> :pending
      found -> {:done, Resp.array(found), state}
    end
  end

  defp try_spec(state, {:wait, target, wanted}) do
    count = Replication.caught_up(state, target)
    if count >= wanted, do: {:done, Resp.integer(count), state}, else: :pending
  end

  defp finish(state, waiter, reply) do
    if waiter.timer, do: Process.cancel_timer(waiter.timer)
    Commands.deliver(state, waiter.pid, reply)
    GenServer.reply(waiter.from, :ok)
  end
end
