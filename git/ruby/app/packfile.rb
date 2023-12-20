# frozen_string_literal: true

require "zlib"
require_relative "repository"

# Unpacks a packfile into loose objects. A pack is "PACK", a version, an object
# count, then the objects. Each one is either a whole object, or a delta: a
# recipe for building it from another object in the pack.
# See https://git-scm.com/docs/gitformat-pack
class Packfile
  TYPE_NAMES = { 1 => "commit", 2 => "tree", 3 => "blob", 4 => "tag" }.freeze
  OFS_DELTA = 6 # the base is given as a distance back in the pack
  REF_DELTA = 7 # the base is given by its hash

  PendingDelta = Struct.new(:offset, :base_offset, :base_hash, :delta)

  # Writes every object in the pack to the repository. Returns how many there were.
  def self.unpack_into(pack, repository)
    new(pack).unpack(repository)
  end

  def initialize(pack)
    @pack = pack.b
    @position = 0
  end

  def unpack(repository)
    raise GitError, "server didn't send a packfile" if @pack.bytesize < 12 || !@pack.start_with?("PACK")

    count = @pack.unpack1("N", offset: 8)
    @position = 12
    by_offset = {}
    by_hash = {}
    pending = []
    store = lambda do |offset, object|
      by_offset[offset] = object
      by_hash[repository.write(object.type, object.content)] = object
    end

    count.times do
      offset = @position
      type, size = read_header
      case type
      when OFS_DELTA
        base_offset = offset - read_offset_distance
        pending << PendingDelta.new(offset, base_offset, nil, inflate(size))
      when REF_DELTA
        base_hash = @pack.byteslice(@position, 20).unpack1("H*")
        @position += 20
        pending << PendingDelta.new(offset, nil, base_hash, inflate(size))
      when *TYPE_NAMES.keys
        store.call(offset, GitObject.new(TYPE_NAMES[type], inflate(size)))
      else
        raise GitError, "unknown object type #{type} in pack"
      end
    end

    # A delta's base may itself be a delta, so keep going until nothing more can be resolved.
    until pending.empty?
      still_waiting = pending.reject do |delta|
        base = if delta.base_hash
                 by_hash[delta.base_hash] || repository.find(delta.base_hash)
               else
                 by_offset[delta.base_offset]
               end
        next false unless base # rejecting it means it's resolved, so keep it waiting

        store.call(delta.offset, GitObject.new(base.type, self.class.apply_delta(base.content, delta.delta)))
        true
      end
      raise GitError, "#{still_waiting.size} delta(s) in the pack have no base object" if still_waiting.size == pending.size

      pending = still_waiting
    end
    count
  end

  # A delta starts with the base's size and the result's size, then a list of
  # instructions: copy a range out of the base, or insert new bytes taken from the delta itself.
  def self.apply_delta(base, delta)
    i = 0
    next_byte = lambda do
      raise GitError, "delta is truncated" if i >= delta.bytesize

      byte = delta.getbyte(i)
      i += 1
      byte
    end
    # A plain little-endian varint, as used for the two sizes at the start of a delta.
    read_size = lambda do
      value = 0
      shift = 0
      loop do
        byte = next_byte.call
        value |= (byte & 0x7F) << shift
        shift += 7
        break if byte.nobits?(0x80)
      end
      value
    end

    base_size = read_size.call
    result_size = read_size.call
    raise GitError, "delta expects a base of #{base_size} bytes, got #{base.bytesize}" if base_size != base.bytesize

    result = String.new(capacity: result_size, encoding: Encoding::BINARY)
    while i < delta.bytesize
      instruction = next_byte.call
      if instruction.anybits?(0x80)
        # Copy. The low 4 bits say which offset bytes follow, the next 3 which size bytes.
        offset = 0
        size = 0
        4.times { |bit| offset |= next_byte.call << (8 * bit) if instruction.anybits?(1 << bit) }
        3.times { |bit| size |= next_byte.call << (8 * bit) if instruction.anybits?(1 << (4 + bit)) }
        size = 0x10000 if size.zero? # zero means 64 KiB, the one size that doesn't fit in the bits
        raise GitError, "delta copies from outside its base" if offset + size > base.bytesize

        result << base.byteslice(offset, size)
      elsif instruction != 0
        # Insert the next `instruction` bytes of the delta as they are.
        raise GitError, "delta is truncated" if i + instruction > delta.bytesize

        result << delta.byteslice(i, instruction)
        i += instruction
      else
        raise GitError, "delta contains a reserved zero instruction"
      end
    end
    raise GitError, "delta produced #{result.bytesize} bytes, expected #{result_size}" if result.bytesize != result_size

    result
  end

  private

  def byte
    raise GitError, "pack ended in the middle of an object" if @position >= @pack.bytesize

    value = @pack.getbyte(@position)
    @position += 1
    value
  end

  # The type, and a size varint whose first 4 bits share a byte with the type.
  def read_header
    b = byte
    type = (b >> 4) & 0x07
    size = b & 0x0F
    shift = 4
    while b.anybits?(0x80)
      b = byte
      size |= (b & 0x7F) << shift
      shift += 7
    end
    [type, size]
  end

  # The OFS_DELTA distance has its own varint flavour: each continuation adds
  # one before shifting, so that no two encodings mean the same number.
  def read_offset_distance
    b = byte
    distance = b & 0x7F
    while b.anybits?(0x80)
      b = byte
      distance = ((distance + 1) << 7) | (b & 0x7F)
    end
    distance
  end

  # Inflates the zlib stream at the current position, and moves past exactly the bytes it used.
  def inflate(expected_size)
    inflater = Zlib::Inflate.new
    output = String.new(encoding: Encoding::BINARY)
    fed = @position
    # Feed the stream a slice at a time, so the rest of the pack isn't copied for every object.
    chunk = [4096, (2 * expected_size) + 64].max
    until inflater.finished?
      raise GitError, "pack ended in the middle of an object" if fed >= @pack.bytesize

      piece = @pack.byteslice(fed, chunk)
      fed += piece.bytesize
      output << inflater.inflate(piece)
    end
    # total_in counts only what zlib used; it stopped at the end of the stream.
    @position += inflater.total_in
    inflater.close
    raise GitError, "pack object is #{output.bytesize} bytes, expected #{expected_size}" if output.bytesize != expected_size

    output
  rescue Zlib::Error => e
    raise GitError, "corrupt object in pack: #{e.message}"
  end
end
