defmodule Bencode do
  @moduledoc """
  Bencode, the format torrent files and trackers use. Decoded values are:

    * strings      -> binaries (they're often binary, like piece hashes)
    * integers     -> integers
    * lists        -> lists
    * dictionaries -> maps with binary keys

  Encoding writes dictionary keys in byte order, which is what bencode
  requires, so re-encoding a decoded value gives back the exact bytes. The
  info hash depends on that.
  """

  @doc "Decodes one value, which must take up all of `data`."
  def decode(data) when is_binary(data) do
    case next(data) do
      {value, <<>>} ->
        value

      {_value, rest} ->
        raise ArgumentError,
              "trailing data after bencoded value at byte #{byte_size(data) - byte_size(rest)}"
    end
  end

  @doc """
  Decodes one value from the start of `data`, and returns `{value, rest}`.
  Some messages have raw bytes after the bencoded part.
  """
  def decode_prefix(data) when is_binary(data), do: next(data)

  defp next(<<>>), do: raise(ArgumentError, "unexpected end of bencoded data")

  defp next(<<?i, rest::binary>>) do
    {digits, rest} = read_until(rest, ?e)
    {String.to_integer(digits), rest}
  end

  defp next(<<?l, rest::binary>>), do: list(rest, [])
  defp next(<<?d, rest::binary>>), do: dictionary(rest, %{})

  defp next(<<digit, _::binary>> = data) when digit in ?0..?9 do
    {digits, rest} = read_until(data, ?:)
    length = String.to_integer(digits)

    case rest do
      <<string::binary-size(length), rest::binary>> -> {string, rest}
      _ -> raise ArgumentError, "string runs past the end of the data"
    end
  end

  defp next(<<type, _::binary>> = data) do
    # We only have what's left of the input here, so say how far from the end it was.
    raise ArgumentError,
          "unexpected byte '#{<<type>>}' #{byte_size(data)} bytes from the end of the data"
  end

  defp list(<<?e, rest::binary>>, items), do: {Enum.reverse(items), rest}

  defp list(data, items) do
    {item, rest} = next(data)
    list(rest, [item | items])
  end

  defp dictionary(<<?e, rest::binary>>, entries), do: {entries, rest}

  defp dictionary(data, entries) do
    {key, rest} = next(data)

    if not is_binary(key) do
      raise ArgumentError, "dictionary key isn't a string"
    end

    {value, rest} = next(rest)
    dictionary(rest, Map.put(entries, key, value))
  end

  defp read_until(data, terminator) do
    case :binary.match(data, <<terminator>>) do
      {at, 1} ->
        <<text::binary-size(at), _terminator, rest::binary>> = data
        {text, rest}

      :nomatch ->
        raise ArgumentError, "unexpected end of bencoded data"
    end
  end

  def encode(value), do: value |> write() |> IO.iodata_to_binary()

  defp write(string) when is_binary(string), do: [Integer.to_string(byte_size(string)), ?:, string]
  defp write(number) when is_integer(number), do: [?i, Integer.to_string(number), ?e]
  defp write(list) when is_list(list), do: [?l, Enum.map(list, &write/1), ?e]

  defp write(map) when is_map(map) do
    # Bencode wants keys in byte order, which is how Erlang compares binaries.
    entries = map |> Enum.sort() |> Enum.map(fn {key, value} -> [write(key), write(value)] end)
    [?d, entries, ?e]
  end

  defp write(other), do: raise(ArgumentError, "can't bencode #{inspect(other)}")
end
