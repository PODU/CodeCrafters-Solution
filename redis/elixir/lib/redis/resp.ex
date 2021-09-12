defmodule Redis.Resp do
  @moduledoc """
  The Redis wire format: encoding replies, and parsing commands out of a byte
  buffer that may hold half a command, or several.

  Everything is a plain binary, so any bytes a client sends come back untouched.
  """

  def ok, do: "+OK\r\n"
  def null_bulk, do: "$-1\r\n"
  def null_array, do: "*-1\r\n"
  def empty_array, do: "*0\r\n"

  def simple(text), do: "+" <> text <> "\r\n"
  def error(message), do: "-" <> message <> "\r\n"
  def integer(value), do: ":" <> Integer.to_string(value) <> "\r\n"

  def bulk(nil), do: null_bulk()

  def bulk(text) when is_binary(text),
    do: IO.iodata_to_binary(["$", Integer.to_string(byte_size(text)), "\r\n", text, "\r\n"])

  @doc "An array of already-encoded items."
  def array(items), do: IO.iodata_to_binary(["*", Integer.to_string(length(items)), "\r\n" | items])

  @doc "An array of bulk strings. That's also exactly how a command looks on the wire."
  def bulk_array(items), do: array(Enum.map(items, &bulk/1))

  def error?(<<"-", _::binary>>), do: true
  def error?(_), do: false

  @doc """
  Takes one command off the front of `buffer`.

  Returns `{:ok, args, rest}`, `:incomplete` when more bytes are needed, or
  `{:error, reason}` when the bytes make no sense. A line that doesn't start
  with `*` is an inline command (what you get from telnet), split on whitespace.
  """
  def parse(<<>>), do: :incomplete

  def parse(<<"*", rest::binary>>) do
    with {line, rest} <- read_line(rest),
         {:ok, count} <- to_int(line) do
      read_bulks(rest, count, [])
    end
  end

  def parse(buffer) do
    case read_line(buffer) do
      :incomplete -> :incomplete
      {line, rest} -> {:ok, Redis.Text.words(line), rest}
    end
  end

  defp read_bulks(rest, count, acc) when count <= 0, do: {:ok, Enum.reverse(acc), rest}
  defp read_bulks(<<>>, _count, _acc), do: :incomplete

  defp read_bulks(<<"$", rest::binary>>, count, acc) do
    with {line, rest} <- read_line(rest),
         {:ok, size} when size >= 0 <- to_int(line) do
      case rest do
        <<value::binary-size(size), _crlf::binary-size(2), tail::binary>> ->
          read_bulks(tail, count - 1, [value | acc])

        _ ->
          :incomplete
      end
    else
      {:ok, _negative} -> {:error, :bad_length}
      other -> other
    end
  end

  defp read_bulks(_other, _count, _acc), do: {:error, :expected_bulk}

  @doc "One line without its line ending, or `:incomplete`."
  def read_line(buffer) do
    case :binary.match(buffer, "\n") do
      :nomatch ->
        :incomplete

      {pos, 1} ->
        line = binary_part(buffer, 0, pos)
        rest = binary_part(buffer, pos + 1, byte_size(buffer) - pos - 1)
        {strip_cr(line), rest}
    end
  end

  defp strip_cr(line) do
    size = byte_size(line)

    if size > 0 and :binary.last(line) == ?\r do
      binary_part(line, 0, size - 1)
    else
      line
    end
  end

  defp to_int(line) do
    case Redis.Num.parse_long(line) do
      {:ok, n} -> {:ok, n}
      :error -> {:error, :bad_integer}
    end
  end
end
