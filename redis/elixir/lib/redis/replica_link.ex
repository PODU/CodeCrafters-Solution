defmodule Redis.ReplicaLink do
  @moduledoc "The replica's side: connect to the master, do the handshake, then apply whatever it sends."

  alias Redis.{Replication, Resp, Store}

  def run(host, port, our_port) do
    case :gen_tcp.connect(String.to_charlist(host), port, [:binary, packet: :raw, active: false]) do
      {:ok, socket} ->
        try do
          handshake(socket, our_port)
        catch
          {:closed, reason} -> IO.puts("Lost the connection to the master: #{inspect(reason)}")
        end

      {:error, reason} ->
        IO.puts("Couldn't connect to the master: #{inspect(reason)}")
    end
  end

  # Each step waits for the master's answer before moving on.
  defp handshake(socket, our_port) do
    send_command(socket, ["PING"])
    {_pong, buffer} = read_line(socket, <<>>)
    send_command(socket, ["REPLCONF", "listening-port", Integer.to_string(our_port)])
    {_ok, buffer} = read_line(socket, buffer)
    send_command(socket, ["REPLCONF", "capa", "psync2"])
    {_ok, buffer} = read_line(socket, buffer)
    send_command(socket, ["PSYNC", "?", "-1"])
    # +FULLRESYNC <id> <offset>
    {_fullresync, buffer} = read_line(socket, buffer)

    # The snapshot is like a bulk string, minus the trailing \r\n. The first
    # propagated commands may already be in the same packet, so keep the rest.
    {header, buffer} = read_line(socket, buffer)
    "$" <> size = header
    {snapshot, buffer} = read_exactly(socket, buffer, String.to_integer(size))
    :ok = Store.load_snapshot(snapshot)
    :ok = Store.connect_master()

    follow(socket, buffer, 0)
  end

  # From here on the master streams its writes. We apply them without replying,
  # except to GETACK, which asks how many bytes we've processed so far.
  defp follow(socket, buffer, processed) do
    case Resp.parse(buffer) do
      {:ok, command, rest} ->
        size = byte_size(buffer) - byte_size(rest)

        cond do
          Replication.get_ack?(command) ->
            # The answer leaves out this GETACK itself, which is still being processed.
            send_command(socket, ["REPLCONF", "ACK", Integer.to_string(processed)])

          command == [] ->
            :ok

          true ->
            Store.from_master(command)
        end

        follow(socket, rest, processed + size)

      :incomplete ->
        follow(socket, buffer <> recv!(socket), processed)

      {:error, reason} ->
        IO.puts("Garbled stream from the master: #{inspect(reason)}")
    end
  end

  defp send_command(socket, command), do: :gen_tcp.send(socket, Resp.bulk_array(command))

  defp read_line(socket, buffer) do
    case Resp.read_line(buffer) do
      :incomplete -> read_line(socket, buffer <> recv!(socket))
      {line, rest} -> {line, rest}
    end
  end

  defp read_exactly(_socket, buffer, size) when byte_size(buffer) >= size do
    <<data::binary-size(size), rest::binary>> = buffer
    {data, rest}
  end

  defp read_exactly(socket, buffer, size), do: read_exactly(socket, buffer <> recv!(socket), size)

  defp recv!(socket) do
    case :gen_tcp.recv(socket, 0) do
      {:ok, data} -> data
      {:error, reason} -> throw({:closed, reason})
    end
  end
end
