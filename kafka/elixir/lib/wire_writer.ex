defmodule WireWriter do
  @moduledoc """
  Encodes Kafka's primitive types as iodata. The mirror image of `WireReader`.
  """

  import Bitwise

  def int8(value), do: <<value::signed-8>>
  def bool(value), do: if(value, do: <<1>>, else: <<0>>)
  def int16(value), do: <<value::signed-big-16>>
  def int32(value), do: <<value::signed-big-32>>
  def int64(value), do: <<value::signed-big-64>>
  def uuid(<<_::binary-size(16)>> = id), do: id

  def unsigned_varint(value) when value < 0x80, do: <<value>>

  def unsigned_varint(value),
    do: <<(value &&& 0x7F) ||| 0x80, unsigned_varint(value >>> 7)::binary>>

  def compact_string(text), do: compact_bytes(text)

  @doc "COMPACT_RECORDS. Null and empty are different: null is written as 0, empty as 1."
  def compact_bytes(nil), do: unsigned_varint(0)
  def compact_bytes(bytes), do: [unsigned_varint(byte_size(bytes) + 1), bytes]

  def compact_array(items, encode_item),
    do: [unsigned_varint(length(items) + 1), Enum.map(items, encode_item)]

  def compact_int32_array(items), do: compact_array(items, &int32/1)

  @doc "An empty set of tagged fields, which ends every flexible-version structure."
  def empty_tagged_fields, do: <<0>>
end
