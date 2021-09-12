defmodule Redis.Replication do
  @moduledoc "The master's side of replication: handshakes, forwarding writes, and WAIT."

  alias Redis.{Args, Commands, Num, Resp, Text}

  @replication_id "8371b4fb1155b71f4a04d3e1bc3e18c4a990aeeb"

  # A snapshot of an empty database, sent to every new replica. Taken from real Redis 7.2.
  @empty_snapshot Base.decode64!(
                    "UkVESVMwMDEx+glyZWRpcy12ZXIFNy4yLjD6CnJlZGlzLWJpdHPAQPoFY3RpbWXCbQi8ZfoIdXNlZC1tZW3CsMQQAPoIYW9mLWJhc2XAAP/wbjv+wP9aog=="
                  )

  @get_ack "*3\r\n$8\r\nREPLCONF\r\n$6\r\nGETACK\r\n$1\r\n*\r\n"

  def info(state) do
    role = if state.is_replica, do: "slave", else: "master"

    IO.iodata_to_binary([
      "# Replication\r\n",
      ["role:", role, "\r\n"],
      ["connected_slaves:", Integer.to_string(length(state.replicas)), "\r\n"],
      ["master_replid:", @replication_id, "\r\n"],
      ["master_repl_offset:", Integer.to_string(state.offset), "\r\n"]
    ])
  end

  def replconf(state, pid, args) do
    if Text.upcase(Args.at(args, 1)) == "ACK" do
      # A replica answering our GETACK. WAIT might be waiting for exactly this.
      offset = Num.parse_long!(Args.at(args, 2))
      client = Commands.client(state, pid)
      {:reply, nil, Commands.put_client(state, pid, %{client | ack_offset: offset})}
    else
      # listening-port and capa are only informational
      {:reply, Resp.ok(), state}
    end
  end

  @doc """
  We always do a full resync: say so, then send the whole (empty) snapshot,
  without a trailing CRLF. The store writes this reply before anything else is
  propagated, so the replica sees it first.
  """
  def psync(state, pid, _args) do
    replicas = if pid in state.replicas, do: state.replicas, else: state.replicas ++ [pid]

    reply =
      IO.iodata_to_binary([
        Resp.simple("FULLRESYNC " <> @replication_id <> " " <> Integer.to_string(state.offset)),
        "$",
        Integer.to_string(byte_size(@empty_snapshot)),
        "\r\n",
        @empty_snapshot
      ])

    {:reply, reply, %{state | replicas: replicas}}
  end

  def propagate(%{replicas: []} = state, _command), do: state

  def propagate(state, command) do
    encoded = Resp.bulk_array(command)
    Enum.each(state.replicas, &Commands.deliver(state, &1, encoded))
    %{state | offset: state.offset + byte_size(encoded)}
  end

  def forget(state, pid), do: %{state | replicas: List.delete(state.replicas, pid)}

  @doc "WAIT numreplicas timeout: how many replicas have everything we've sent so far?"
  def wait(state, _pid, args) do
    wanted = Num.parse_int!(Args.at(args, 1))
    timeout = Num.parse_long!(Args.at(args, 2))

    # Nothing's been written yet, so every replica is trivially up to date.
    if state.offset == 0 or state.replicas == [] do
      {:reply, Resp.integer(length(state.replicas)), state}
    else
      target = state.offset
      Enum.each(state.replicas, &Commands.deliver(state, &1, @get_ack))
      state = %{state | offset: state.offset + byte_size(@get_ack)}
      caught_up = caught_up(state, target)

      cond do
        caught_up >= wanted or timeout < 0 -> {:reply, Resp.integer(caught_up), state}
        timeout == 0 -> {:block, {:wait, target, wanted}, :infinity, state}
        true -> {:block, {:wait, target, wanted}, timeout, state}
      end
    end
  end

  @doc "How many replicas have acknowledged at least `target` bytes."
  def caught_up(state, target) do
    Enum.count(state.replicas, fn pid ->
      case Map.get(state.clients, pid) do
        nil -> false
        client -> client.ack_offset >= target
      end
    end)
  end

  def get_ack?([command, subcommand | _]),
    do: Text.upcase(command) == "REPLCONF" and Text.upcase(subcommand) == "GETACK"

  def get_ack?(_command), do: false
end
