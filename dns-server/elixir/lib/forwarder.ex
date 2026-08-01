defmodule Forwarder do
  @moduledoc """
  Passes questions on to another DNS server. That server only answers
  messages with a single question in them, so each question goes on its own.
  """

  alias Message.Header

  # Clients usually give up after about two seconds, so leave time to answer them anyway.
  @timeout_ms 1000

  @doc """
  The upstream server's answers to one question. upstream is `{host, port}`.
  Returns `{:ok, answers}`, `:no_reply` if it never replied, or
  `{:error, reason}` if the query couldn't be sent or received.
  """
  def resolve({host, port}, question, recursion_desired) do
    # A fresh ID for each query, so a late reply to some earlier query can't be mistaken for this one.
    id = :rand.uniform(0x10000) - 1

    query =
      Message.encode(%Message{
        header: %Header{id: id, recursion_desired: recursion_desired},
        questions: [question]
      })

    # Each query gets its own socket, so replies can't get mixed up between processes.
    with {:ok, socket} <- :gen_udp.open(0, [:binary, active: false, buffer: 4096]) do
      try do
        with :ok <- :gen_udp.send(socket, host, port, query) do
          await_reply(socket, id, System.monotonic_time(:millisecond) + @timeout_ms)
        end
      after
        :gen_udp.close(socket)
      end
    end
  end

  # Waits for the reply with our ID, skipping anything garbled or meant for
  # someone else. Stray packets don't get to stretch the wait past the deadline.
  defp await_reply(socket, id, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      :no_reply
    else
      case :gen_udp.recv(socket, 0, remaining) do
        {:ok, {_address, _port, packet}} ->
          case Message.parse(packet) do
            {:ok, %Message{header: %Header{response: true, id: ^id}, answers: answers}} ->
              {:ok, answers}

            _ ->
              await_reply(socket, id, deadline)
          end

        {:error, :timeout} ->
          :no_reply

        {:error, reason} ->
          {:error, reason}
      end
    end
  end
end
