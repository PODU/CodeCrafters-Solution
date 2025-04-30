defmodule WireReader do
  @moduledoc """
  Reads Kafka's primitive types off the front of a binary. Everything is
  big-endian. Each function returns `{value, rest}`.

  "Compact" types belong to the newer flexible versions: their lengths are
  unsigned varints holding length + 1, so 0 can mean null.
  """

  import Bitwise

  def int8(<<value::signed-8, rest::binary>>), do: {value, rest}
  def int16(<<value::signed-big-16, rest::binary>>), do: {value, rest}
  def int32(<<value::signed-big-32, rest::binary>>), do: {value, rest}
  def int64(<<value::signed-big-64, rest::binary>>), do: {value, rest}
  def uuid(<<id::binary-size(16), rest::binary>>), do: {id, rest}

  @doc "Seven bits per byte, low bits first. The top bit says another byte follows."
  def unsigned_varint(binary), do: unsigned_varint(binary, 0, 0)

  defp unsigned_varint(<<1::1, bits::7, rest::binary>>, shift, value) when shift < 63,
    do: unsigned_varint(rest, shift + 7, value ||| bits <<< shift)

  defp unsigned_varint(<<0::1, bits::7, rest::binary>>, shift, value),
    do: {value ||| bits <<< shift, rest}

  @doc "Signed varints are zigzag encoded, so small negative numbers stay small: 0, -1, 1, -2..."
  def varint(binary) do
    {raw, rest} = unsigned_varint(binary)
    {bxor(raw >>> 1, -(raw &&& 1)), rest}
  end

  def varlong(binary), do: varint(binary)

  @doc "The old-style string: an int16 length, -1 for null."
  def nullable_string(<<length::signed-big-16, rest::binary>>) when length < 0, do: {nil, rest}

  def nullable_string(<<length::signed-big-16, text::binary-size(length), rest::binary>>),
    do: {text, rest}

  def compact_string(binary), do: compact_bytes(binary)

  @doc "COMPACT_BYTES / COMPACT_RECORDS: raw bytes, possibly null."
  def compact_bytes(binary) do
    case unsigned_varint(binary) do
      {0, rest} ->
        {nil, rest}

      {length_plus_one, rest} ->
        size = length_plus_one - 1
        <<bytes::binary-size(size), rest::binary>> = rest
        {bytes, rest}
    end
  end

  @doc "Decodes a compact array, using `decode_item` (binary -> {item, rest}) for each element. Null counts as empty."
  def compact_array(binary, decode_item) do
    {length, rest} = unsigned_varint(binary)
    decode_items(rest, max(length - 1, 0), decode_item, [])
  end

  defp decode_items(rest, 0, _decode_item, items), do: {Enum.reverse(items), rest}

  defp decode_items(binary, count, decode_item, items) do
    {item, rest} = decode_item.(binary)
    decode_items(rest, count - 1, decode_item, [item | items])
  end

  def int32_array(binary), do: compact_array(binary, &int32/1)

  @doc "Tagged fields are optional extras. We don't use any, so we just step over them. Returns the rest."
  def skip_tagged_fields(binary) do
    {count, rest} = unsigned_varint(binary)

    Enum.reduce(List.duplicate(nil, count), rest, fn _, binary ->
      {_tag, binary} = unsigned_varint(binary)
      {size, binary} = unsigned_varint(binary)
      <<_field::binary-size(size), binary::binary>> = binary
      binary
    end)
  end
end
