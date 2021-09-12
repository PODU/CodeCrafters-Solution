defmodule Redis.Connection do
  @moduledoc """
  One process per client. It reads bytes, cuts them into commands (a command
  may span many reads, and one read may hold many commands) and hands each to
  the store in order. The store writes the replies.
  """

  alias Redis.{Resp, Store}

  def serve(socket) do
    :ok = Store.connect(socket)
    loop(socket, <<>>)
  end

  defp loop(socket, buffer) do
    case :gen_tcp.recv(socket, 0) do
      {:ok, data} ->
        case run_commands(buffer <> data) do
          {:ok, rest} -> loop(socket, rest)
          :close -> :gen_tcp.close(socket)
        end

      # A client vanishing mid-command is routine. The store's monitor cleans up.
      {:error, _reason} ->
        :gen_tcp.close(socket)
    end
  end

  defp run_commands(buffer) do
    case Resp.parse(buffer) do
      {:ok, [], rest} ->
        run_commands(rest)

      {:ok, args, rest} ->
        case Store.command(args) do
          :ok -> run_commands(rest)
          _unknown_client -> :close
        end

      :incomplete ->
        {:ok, buffer}

      {:error, _protocol_error} ->
        :close
    end
  end
end
