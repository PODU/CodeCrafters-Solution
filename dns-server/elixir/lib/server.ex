defmodule Server do
  @moduledoc "Listens for DNS queries over UDP and answers each one in its own process."

  alias Message.{Header, Question, ResourceRecord}

  @type_a 1
  @class_in 1
  # Handed out when there's no upstream server, or it had nothing for us.
  @placeholder_address <<8, 8, 8, 8>>
  @placeholder_ttl 60
  @not_implemented 4
  @format_error 1

  @doc """
  Listens on the port and serves forever. upstream is `{host, port}`, or nil
  to answer everything ourselves. Only returns if opening or reading the socket fails.
  """
  def serve(upstream, port) do
    # Room for messages up to 4KB. Anything longer is cut short, and most likely won't parse.
    case :gen_udp.open(port, [:binary, active: false, buffer: 4096]) do
      {:ok, socket} ->
        IO.puts("Listening on UDP port #{port}")
        receive_loop(socket, upstream)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp receive_loop(socket, upstream) do
    case :gen_udp.recv(socket, 0) do
      {:ok, {address, port, request}} ->
        # Forwarding can take a while, so don't make other clients wait behind it.
        # Any process may send on the socket, so the reply goes straight back from there.
        spawn(fn -> respond(socket, {address, port}, request, upstream) end)
        receive_loop(socket, upstream)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp respond(socket, {address, port} = client, request, upstream) do
    case answer(request, upstream) do
      {:reply, reply} ->
        case :gen_udp.send(socket, address, port, reply) do
          :ok -> :ok
          {:error, reason} -> report_failure(client, :inet.format_error(reason))
        end

      :no_reply ->
        :ok

      {:error, message} ->
        report_failure(client, message)
    end
  end

  defp report_failure({address, port}, message) do
    IO.puts(:stderr, "Couldn't answer #{:inet.ntoa(address)}:#{port}: #{message}")
  end

  @doc """
  Builds the reply to one request: `{:reply, bytes}`, `:no_reply` when it's
  too broken to reply to, or `{:error, message}` when forwarding failed.
  """
  def answer(request, upstream) do
    case Message.parse(request) do
      {:error, _reason} ->
        format_error_reply(request)

      {:ok, %Message{header: %Header{response: true}}} ->
        # Someone sent us a reply; answering it could start an endless back-and-forth.
        :no_reply

      {:ok, %Message{header: %Header{opcode: opcode} = header, questions: questions}}
      when opcode != 0 ->
        # Only standard queries (opcode 0) are supported.
        {:reply,
         reply(header.id, opcode, header.recursion_desired, @not_implemented, questions, [])}

      {:ok, %Message{header: header, questions: questions}} ->
        resolve(header, questions, upstream)
    end
  end

  # We can still say "format error", as long as there's an ID to reply to.
  defp format_error_reply(<<id::16, _::binary>>),
    do: {:reply, reply(id, 0, false, @format_error, [], [])}

  defp format_error_reply(_too_short), do: :no_reply

  # Ask about every question at once, so that several questions take no
  # longer than one. The answers still go out in question order.
  defp resolve(header, questions, upstream) do
    results =
      questions
      |> Enum.map(fn question ->
        Task.async(fn -> answers_for(question, header.recursion_desired, upstream) end)
      end)
      |> Task.await_many(:infinity)

    if Enum.all?(results, &match?({:ok, _}, &1)) do
      answers = Enum.flat_map(results, fn {:ok, answers} -> answers end)
      {:reply, reply(header.id, 0, header.recursion_desired, 0, questions, answers)}
    else
      {:error, "couldn't resolve a question"}
    end
  end

  defp answers_for(question, _recursion_desired, nil), do: {:ok, placeholder_answers(question)}

  defp answers_for(question, recursion_desired, upstream) do
    case Forwarder.resolve(upstream, question, recursion_desired) do
      {:ok, [_ | _] = answers} -> {:ok, answers}
      {:error, reason} -> {:error, reason}
      # No reply, or an empty answer.
      _ -> {:ok, placeholder_answers(question)}
    end
  end

  # Nobody to ask, or they didn't know: answer A questions with a fixed address.
  defp placeholder_answers(%Question{name: name, type: @type_a, class: @class_in}) do
    [
      %ResourceRecord{
        name: name,
        type: @type_a,
        class: @class_in,
        ttl: @placeholder_ttl,
        data: @placeholder_address
      }
    ]
  end

  defp placeholder_answers(_question), do: []

  defp reply(id, opcode, recursion_desired, response_code, questions, answers) do
    header = %Header{
      id: id,
      response: true,
      opcode: opcode,
      recursion_desired: recursion_desired,
      response_code: response_code
    }

    Message.encode(%Message{header: header, questions: questions, answers: answers})
  end
end
