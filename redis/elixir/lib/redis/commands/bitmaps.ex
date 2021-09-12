defmodule Redis.Commands.Bitmaps do
  @moduledoc """
  Bitmaps aren't a type of their own. They're ordinary strings read and written
  one bit at a time, and bit 0 is the highest bit of the first byte.
  """

  import Bitwise

  alias Redis.{Args, Db, Num, Resp, Text}

  # Real Redis stops at 512MB strings, which is 2^32 bits.
  @max_offset (1 <<< 32) - 1

  def setbit(state, _pid, args) do
    key = Args.at(args, 1)
    offset = parse_offset(Args.at(args, 2))
    bit = Args.at(args, 3)

    if bit != "0" and bit != "1" do
      Args.error!("ERR bit is not an integer or out of range")
    end

    bytes = bytes_of(state, key)
    index = offset >>> 3

    bytes =
      if index >= byte_size(bytes),
        do: bytes <> :binary.copy(<<0>>, index + 1 - byte_size(bytes)),
        else: bytes

    <<before::binary-size(index), current, rest::binary>> = bytes
    mask = 0x80 >>> (offset &&& 7)
    previous = if (current &&& mask) != 0, do: 1, else: 0
    updated = if bit == "1", do: current ||| mask, else: current &&& (bnot(mask) &&& 0xFF)

    state = Db.put(state, key, {:string, <<before::binary, updated, rest::binary>>})
    {:reply, Resp.integer(previous), state}
  end

  def getbit(state, _pid, args) do
    bytes = bytes_of(state, Args.at(args, 1))
    offset = parse_offset(Args.at(args, 2))
    index = offset >>> 3

    if index >= byte_size(bytes) do
      {:reply, Resp.integer(0), state}
    else
      set? = (:binary.at(bytes, index) &&& 0x80 >>> (offset &&& 7)) != 0
      {:reply, Resp.integer(if(set?, do: 1, else: 0)), state}
    end
  end

  def strlen(state, _pid, args),
    do: {:reply, Resp.integer(byte_size(bytes_of(state, Args.at(args, 1)))), state}

  def bitcount(state, _pid, args) do
    bytes = bytes_of(state, Args.at(args, 1))
    size = byte_size(bytes)

    {first, last} =
      if length(args) >= 4 do
        # Byte positions, inclusive, and negative ones count back from the end.
        first = clamp(Num.parse_long!(Args.at(args, 2)), size)
        last = min(clamp(Num.parse_long!(Args.at(args, 3)), size), size - 1)
        {first, last}
      else
        {0, size - 1}
      end

    count =
      if first > last,
        do: 0,
        else: count_bits(binary_part(bytes, first, last - first + 1), 0)

    {:reply, Resp.integer(count), state}
  end

  def bitop(state, _pid, args) do
    operation = Text.upcase(Args.at(args, 1))
    destination = Args.at(args, 2)
    sources = Enum.drop(args, 3)
    if sources == [], do: raise(Redis.WrongArity)

    if operation == "NOT" and length(sources) != 1 do
      Args.error!("ERR BITOP NOT must be called with a single source key.")
    end

    inputs = Enum.map(sources, &bytes_of(state, &1))
    size = inputs |> Enum.map(&byte_size/1) |> Enum.max()

    if size > 0 and length(inputs) >= 2 and operation not in ["AND", "OR", "XOR"] do
      Args.error!("ERR syntax error")
    end

    state =
      if size == 0 do
        state |> Db.remove(destination) |> elem(1)
      else
        bits = size * 8
        # Shorter inputs act as if they were padded out with zero bytes.
        [first | rest] =
          Enum.map(inputs, fn input ->
            :binary.decode_unsigned(input <> :binary.copy(<<0>>, size - byte_size(input)))
          end)

        combined =
          case operation do
            "AND" -> Enum.reduce(rest, first, &band/2)
            "OR" -> Enum.reduce(rest, first, &bor/2)
            "XOR" -> Enum.reduce(rest, first, &bxor/2)
            "NOT" -> bxor(first, (1 <<< bits) - 1)
            # A single source with an unknown operation is copied as it is.
            _ -> first
          end

        state
        |> Db.put(destination, {:string, <<combined::size(bits)>>})
        |> Db.expire_at(destination, nil)
      end

    {:reply, Resp.integer(size), state}
  end

  defp bytes_of(state, key), do: Db.get_typed(state, key, :string) || <<>>

  defp count_bits(<<>>, count), do: count
  defp count_bits(<<bit::1, rest::bitstring>>, count), do: count_bits(rest, count + bit)

  defp clamp(index, size) do
    index = if index < 0, do: index + size, else: index
    max(0, min(index, 2_147_483_647))
  end

  defp parse_offset(text) do
    case Num.parse_long(text) do
      {:ok, offset} when offset >= 0 and offset <= @max_offset -> offset
      _ -> Args.error!("ERR bit offset is not an integer or out of range")
    end
  end
end
