defmodule Git.PktLine do
  @moduledoc """
  Git's pkt-line framing: four hex digits giving the length (including those
  four digits), then the data. "0000" is a flush packet that marks the end of
  a section, and it carries no data.
  """

  @doc "Frames one line."
  def encode(line) do
    length = (byte_size(line) + 4) |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(4, "0")
    [length, line]
  end

  def flush, do: "0000"

  @doc "Splits off the next line: `{data, rest}`, with `nil` data for a flush packet."
  def next(<<"0000", rest::binary>>), do: {nil, rest}

  def next(<<hex::binary-size(4), rest::binary>> = data) do
    length =
      case Integer.parse(hex, 16) do
        {value, ""} -> value
        _ -> raise Git.Error, "malformed pkt-line"
      end

    if length < 4 or length > byte_size(data) do
      raise Git.Error, "malformed pkt-line"
    end

    size = length - 4
    <<line::binary-size(size), remaining::binary>> = rest
    {line, remaining}
  end

  @doc "Every line in `data`, in order, with `nil` for flush packets."
  def decode_all(data), do: decode_all(data, [])

  defp decode_all(data, acc) when byte_size(data) < 4, do: Enum.reverse(acc)

  defp decode_all(data, acc) do
    {line, rest} = next(data)
    decode_all(rest, [line | acc])
  end
end
