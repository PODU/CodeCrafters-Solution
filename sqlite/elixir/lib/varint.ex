defmodule Varint do
  @moduledoc """
  SQLite's variable-length integers. A varint is 1 to 9 bytes. Each of the
  first eight bytes gives 7 bits and uses its high bit to say "more follows".
  A ninth byte, if there is one, gives all 8 of its bits.

  Fixed-size big-endian numbers don't need a module: they're binary patterns.
  """

  import Bitwise

  @doc "Reads a varint off the front of a binary. Returns it and the rest of the binary."
  def read(binary), do: read(binary, 0, 1)

  # Nine bytes make 64 bits, which SQLite reads as a signed number.
  defp read(<<byte, rest::binary>>, value, 9) do
    <<signed::signed-64>> = <<value <<< 8 ||| byte::64>>
    {signed, rest}
  end

  defp read(<<1::1, bits::7, rest::binary>>, value, count),
    do: read(rest, value <<< 7 ||| bits, count + 1)

  defp read(<<0::1, bits::7, rest::binary>>, value, _count), do: {value <<< 7 ||| bits, rest}
end
