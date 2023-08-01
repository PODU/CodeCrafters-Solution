defmodule Git.Packfile do
  @moduledoc """
  Unpacks a packfile into loose objects. A pack is "PACK", a version, an object
  count, then the objects. Each one is either a whole object, or a delta: a
  recipe for building it from another object in the pack.
  See https://git-scm.com/docs/gitformat-pack
  """

  import Bitwise
  alias Git.Repository

  @type_names %{1 => "commit", 2 => "tree", 3 => "blob", 4 => "tag"}
  # The base is given as a distance back in the pack.
  @ofs_delta 6
  # The base is given by its hash.
  @ref_delta 7

  @doc "Writes every object in the pack to the repository. Returns how many there were."
  def unpack_into(pack, repo) do
    count =
      case pack do
        <<"PACK", _version::32, count::32, _::binary>> -> count
        _ -> raise Git.Error, "server didn't send a packfile"
      end

    {by_offset, by_hash, pending} = read_objects(pack, repo, count, 12, %{}, %{}, [])
    resolve(repo, by_offset, by_hash, Enum.reverse(pending))
    count
  end

  defp read_objects(_pack, _repo, 0, _position, by_offset, by_hash, pending),
    do: {by_offset, by_hash, pending}

  defp read_objects(pack, repo, remaining, offset, by_offset, by_hash, pending) do
    first = :binary.at(pack, offset)
    type = first >>> 4 &&& 0x07
    # The size is a varint whose first 4 bits share a byte with the type.
    {size, position} = read_size(pack, first &&& 0x0F, 4, first, offset + 1)

    cond do
      type == @ofs_delta ->
        {distance, position} = read_offset_distance(pack, position)
        {delta, next} = inflate(pack, position, size)
        pending = [%{offset: offset, base: {:offset, offset - distance}, delta: delta} | pending]
        read_objects(pack, repo, remaining - 1, next, by_offset, by_hash, pending)

      type == @ref_delta ->
        base_hash = Repository.to_hex(binary_part(pack, position, 20))
        {delta, next} = inflate(pack, position + 20, size)
        pending = [%{offset: offset, base: {:hash, base_hash}, delta: delta} | pending]
        read_objects(pack, repo, remaining - 1, next, by_offset, by_hash, pending)

      Map.has_key?(@type_names, type) ->
        {content, next} = inflate(pack, position, size)
        object = {@type_names[type], content}
        hash = Repository.write(repo, @type_names[type], content)

        read_objects(
          pack,
          repo,
          remaining - 1,
          next,
          Map.put(by_offset, offset, object),
          Map.put(by_hash, hash, object),
          pending
        )

      true ->
        raise Git.Error, "unknown object type #{type} in pack"
    end
  end

  defp read_size(pack, size, shift, byte, position) do
    if (byte &&& 0x80) == 0 do
      {size, position}
    else
      next = :binary.at(pack, position)
      read_size(pack, size ||| (next &&& 0x7F) <<< shift, shift + 7, next, position + 1)
    end
  end

  # The OFS_DELTA distance has its own varint flavour: each continuation adds
  # one before shifting, so that no two encodings mean the same number.
  defp read_offset_distance(pack, position) do
    first = :binary.at(pack, position)
    read_offset_distance(pack, first &&& 0x7F, first, position + 1)
  end

  defp read_offset_distance(pack, distance, byte, position) do
    if (byte &&& 0x80) == 0 do
      {distance, position}
    else
      next = :binary.at(pack, position)
      read_offset_distance(pack, (distance + 1) <<< 7 ||| (next &&& 0x7F), next, position + 1)
    end
  end

  defp inflate(pack, position, expected_size) do
    {output, used} = inflate_exact(binary_part(pack, position, byte_size(pack) - position))

    if byte_size(output) != expected_size do
      raise Git.Error, "pack ended in the middle of an object"
    end

    {output, position + used}
  end

  @doc """
  Inflates the zlib stream at the start of `data`, returning `{output, compressed_bytes_used}`.

  The pack doesn't store compressed lengths, so this is how we find where the next
  object starts. Erlang's :zlib doesn't report how much input it consumed, so:
  inflate (zlib stops at the end of the stream and ignores what follows), then
  look for the stream's trailer, the big-endian Adler-32 of the output. The first
  place it appears where the bytes up to it decompress to the same output is the
  end of the stream: any shorter slice is a truncated stream and fails.
  """
  def inflate_exact(data) do
    z = :zlib.open()

    output =
      try do
        # inflateInit/1 uses the `cut` end-of-stream behaviour: whatever follows
        # the end of this object's stream (the rest of the pack) is ignored.
        :ok = :zlib.inflateInit(z)
        drain(z, :zlib.safeInflate(z, data), [])
      after
        :zlib.close(z)
      end

    # zlib's worst case is a little over the input size; this bound is generous.
    search_end = min(byte_size(data), byte_size(output) * 2 + 1024)
    trailer = <<:erlang.adler32(output)::32>>

    case find_stream_end(data, trailer, output, 2, search_end) do
      nil -> raise Git.Error, "corrupt object in pack"
      used -> {output, used}
    end
  end

  # Tries each place the trailer appears, one byte further each time, so that
  # overlapping matches aren't skipped.
  defp find_stream_end(_data, _trailer, _output, from, search_end) when search_end - from < 4, do: nil

  defp find_stream_end(data, trailer, output, from, search_end) do
    case :binary.match(data, trailer, scope: {from, search_end - from}) do
      :nomatch ->
        nil

      {start, _length} ->
        stream_end = start + 4

        if decompresses_to?(binary_part(data, 0, stream_end), output),
          do: stream_end,
          else: find_stream_end(data, trailer, output, start + 1, search_end)
    end
  end

  defp drain(z, {:continue, output}, acc), do: drain(z, :zlib.safeInflate(z, []), [acc | output])
  defp drain(_z, {:finished, output}, acc), do: IO.iodata_to_binary([acc | output])

  defp decompresses_to?(slice, output) do
    :zlib.uncompress(slice) == output
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  # A delta's base may itself be a delta, so keep going until nothing more can be resolved.
  defp resolve(_repo, _by_offset, _by_hash, []), do: :ok

  defp resolve(repo, by_offset, by_hash, pending) do
    {by_offset, by_hash, waiting} =
      Enum.reduce(pending, {by_offset, by_hash, []}, fn delta, {by_offset, by_hash, waiting} ->
        base =
          case delta.base do
            {:offset, offset} -> Map.get(by_offset, offset)
            {:hash, hash} -> Map.get(by_hash, hash) || from_repository(repo, hash)
          end

        case base do
          nil ->
            {by_offset, by_hash, [delta | waiting]}

          {type, content} ->
            object = {type, apply_delta(content, delta.delta)}
            hash = Repository.write(repo, type, elem(object, 1))
            {Map.put(by_offset, delta.offset, object), Map.put(by_hash, hash, object), waiting}
        end
      end)

    if length(waiting) == length(pending) do
      raise Git.Error, "#{length(waiting)} delta(s) in the pack have no base object"
    end

    resolve(repo, by_offset, by_hash, Enum.reverse(waiting))
  end

  defp from_repository(repo, hash) do
    Repository.read(repo, hash)
  rescue
    _ -> nil
  end

  @doc """
  A delta starts with the base's size and the result's size, then a list of
  instructions: copy a range out of the base, or insert new bytes taken from the delta itself.
  """
  def apply_delta(base, delta) do
    {base_size, rest} = read_varint(delta, 0, 0)
    {result_size, instructions} = read_varint(rest, 0, 0)

    if base_size != byte_size(base) do
      raise Git.Error, "delta expects a base of #{base_size} bytes, got #{byte_size(base)}"
    end

    result = instructions |> run(base, []) |> IO.iodata_to_binary()

    if byte_size(result) != result_size do
      raise Git.Error, "delta produced #{byte_size(result)} bytes, expected #{result_size}"
    end

    result
  end

  # A plain little-endian varint, as used for the two sizes at the start of a delta.
  defp read_varint(<<more::1, bits::7, rest::binary>>, shift, value) do
    value = value ||| bits <<< shift
    if more == 1, do: read_varint(rest, shift + 7, value), else: {value, rest}
  end

  defp run(<<>>, _base, acc), do: Enum.reverse(acc)

  # Copy. The low 4 bits say which offset bytes follow, the next 3 which size bytes.
  defp run(<<1::1, s2::1, s1::1, s0::1, o3::1, o2::1, o1::1, o0::1, rest::binary>>, base, acc) do
    {offset, rest} = take_bytes(rest, [o0, o1, o2, o3])
    {size, rest} = take_bytes(rest, [s0, s1, s2])
    # Zero means 64 KiB, the one size that doesn't fit in the bits.
    size = if size == 0, do: 0x10000, else: size

    if offset + size > byte_size(base) do
      raise Git.Error, "delta copies past the end of its base"
    end

    run(rest, base, [binary_part(base, offset, size) | acc])
  end

  defp run(<<0::1, 0::7, _rest::binary>>, _base, _acc),
    do: raise(Git.Error, "delta contains a reserved zero instruction")

  # Insert the next `count` bytes of the delta as they are.
  defp run(<<0::1, count::7, rest::binary>>, base, acc) do
    <<data::binary-size(count), rest::binary>> = rest
    run(rest, base, [data | acc])
  end

  defp take_bytes(data, flags) do
    {value, rest, _} =
      Enum.reduce(flags, {0, data, 0}, fn
        1, {value, <<byte, rest::binary>>, index} -> {value ||| byte <<< (8 * index), rest, index + 1}
        0, {value, rest, index} -> {value, rest, index + 1}
      end)

    {value, rest}
  end
end
