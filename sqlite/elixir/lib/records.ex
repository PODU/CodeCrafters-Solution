defmodule Records do
  @moduledoc """
  The record format, which is how SQLite stores a row: a header listing each
  column's "serial type", then the column values back to back.
  https://www.sqlite.org/fileformat.html#record_format

  Values come back as nil, integers, floats, text (a UTF-8 binary) or
  `{:blob, bytes}`. Infinite floats come back as `:infinity` or
  `:neg_infinity`, since the BEAM has no float for them.
  """

  def decode(payload, text_encoding) do
    # The header size includes the varint that holds it.
    {header_size, after_size} = Varint.read(payload)
    types_size = header_size - (byte_size(payload) - byte_size(after_size))
    <<types::binary-size(types_size), body::binary>> = after_size

    {values, _rest} =
      types
      |> serial_types([])
      |> Enum.map_reduce(body, fn type, body -> read_value(type, body, text_encoding) end)

    values
  end

  defp serial_types(<<>>, types), do: Enum.reverse(types)

  defp serial_types(header, types) do
    {type, rest} = Varint.read(header)
    serial_types(rest, [type | types])
  end

  defp read_value(0, body, _encoding), do: {nil, body}

  defp read_value(type, body, _encoding) when type in 1..6 do
    bits = elem({8, 16, 24, 32, 48, 64}, type - 1)
    <<value::signed-size(bits), rest::binary>> = body
    {value, rest}
  end

  defp read_value(7, <<bits::binary-size(8), rest::binary>>, _encoding), do: {real(bits), rest}

  # The constants 0 and 1 take no space in the body at all.
  defp read_value(8, body, _encoding), do: {0, body}
  defp read_value(9, body, _encoding), do: {1, body}

  defp read_value(type, _body, _encoding) when type in [10, 11],
    do: raise("reserved serial type #{type}")

  # From 12 up: even numbers are blobs, odd numbers are text.
  defp read_value(type, body, _encoding) when rem(type, 2) == 0 do
    size = div(type - 12, 2)
    <<blob::binary-size(size), rest::binary>> = body
    {{:blob, blob}, rest}
  end

  defp read_value(type, body, encoding) do
    size = div(type - 13, 2)
    <<text::binary-size(size), rest::binary>> = body
    {text(text, encoding), rest}
  end

  defp real(<<0::1, 0x7FF::11, 0::52>>), do: :infinity
  defp real(<<1::1, 0x7FF::11, 0::52>>), do: :neg_infinity
  # NaN. SQLite itself never stores it: it writes NULL instead.
  defp real(<<_::1, 0x7FF::11, _::52>>), do: nil
  defp real(<<value::float-64>>), do: value

  # Text is kept as UTF-8 whatever the file uses. Bad bytes become U+FFFD.
  defp text(bytes, :utf8), do: String.replace_invalid(bytes)

  defp text(bytes, encoding) do
    case :unicode.characters_to_binary(bytes, encoding, :utf8) do
      text when is_binary(text) -> text
      {_error, good, _rest} -> good <> "\u{FFFD}"
    end
  end
end
