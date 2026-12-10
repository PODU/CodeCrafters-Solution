# frozen_string_literal: true

# Byte-level BPE tokenizer for the CodeCrafters "Build your own Tokenizer" challenge.

require "json"

FIRST_MERGE_ID = 256

# GPT-2's split pattern, adapted for Ruby's Onigmo engine:
# - Ruby's \s and \S are ASCII-only, so they become \p{Space} / \P{Space}
#   (Unicode White_Space), which lets U+00A0 count as whitespace.
# - Ruby's $ matches at every line end, so \s++$ becomes \p{Space}++\z.
# Possessive quantifiers (++) and lookahead are supported as-is.
GPT2_SPLIT = /'(?:[sdmt]|ll|ve|re)| ?\p{L}++| ?\p{N}++| ?[^\p{Space}\p{L}\p{N}]++|\p{Space}++\z|\p{Space}+(?!\P{Space})|\p{Space}/

REPLACEMENT = "�".b.freeze

def pair_key(a, b) = (a << 20) | b # IDs stay well below 2**20

# Most frequent neighbouring pair; ties go to the pair seen first
# (Hash preserves insertion order).
def top_pair(ids)
  counts = {}
  ids.each_cons(2) do |a, b|
    entry = (counts[pair_key(a, b)] ||= [a, b, 0])
    entry[2] += 1
  end
  best = nil
  counts.each_value { |entry| best = entry if best.nil? || entry[2] > best[2] }
  best && best[0, 2]
end

# Replaces non-overlapping occurrences of [left, right], scanning left to right.
def merge(ids, (left, right), new_id)
  out = []
  i = 0
  while i < ids.length
    if i + 1 < ids.length && ids[i] == left && ids[i + 1] == right
      out << new_id
      i += 2
    else
      out << ids[i]
      i += 1
    end
  end
  out
end

def train(data, num_merges)
  ids = data.bytes
  merges = []
  num_merges.times do |i|
    pair = top_pair(ids)
    break if pair.nil?

    ids = merge(ids, pair, FIRST_MERGE_ID + i)
    merges << pair
  end
  merges
end

def merge_ranks(merges)
  ranks = {}
  merges.each_with_index { |(a, b), rank| ranks[pair_key(a, b)] ||= rank }
  ranks
end

# Applies learned merges by rank, earliest first, until none applies.
def encode_ids(ids, ranks)
  while ids.length >= 2
    best_rank = nil
    best = nil
    ids.each_cons(2) do |a, b|
      rank = ranks[pair_key(a, b)]
      if rank && (best_rank.nil? || rank < best_rank)
        best_rank = rank
        best = [a, b]
      end
    end
    break if best.nil?

    ids = merge(ids, best, FIRST_MERGE_ID + best_rank)
  end
  ids
end

# Decodes UTF-8 with one U+FFFD per maximal subpart of an ill-formed sequence
# (Unicode chapter 3). Returns a valid UTF-8 String.
def decode_utf8_lossy(buf)
  bytes = buf.bytes
  out = String.new(capacity: bytes.length, encoding: Encoding::BINARY)
  i = 0
  while i < bytes.length
    b = bytes[i]
    if b < 0x80
      out << b
      i += 1
      next
    end
    # Sequence length and the allowed range for the second byte.
    size, lo, hi =
      case b
      when 0xC2..0xDF then [2, 0x80, 0xBF]
      when 0xE0 then [3, 0xA0, 0xBF]
      when 0xE1..0xEC, 0xEE..0xEF then [3, 0x80, 0xBF]
      when 0xED then [3, 0x80, 0x9F]
      when 0xF0 then [4, 0x90, 0xBF]
      when 0xF1..0xF3 then [4, 0x80, 0xBF]
      when 0xF4 then [4, 0x80, 0x8F]
      end
    if size.nil? # 0x80-0xC1 and 0xF5-0xFF never start a character
      out << REPLACEMENT
      i += 1
      next
    end
    n = 1
    while n < size && i + n < bytes.length
      c = bytes[i + n]
      ok = n == 1 ? c.between?(lo, hi) : c.between?(0x80, 0xBF)
      break unless ok

      n += 1
    end
    if n == size
      bytes[i, size].each { |x| out << x }
    else
      out << REPLACEMENT
    end
    i += n
  end
  out.force_encoding(Encoding::UTF_8)
end

def gpt2_chunks(data)
  decode_utf8_lossy(data).scan(GPT2_SPLIT)
end

def encode(data, merges, pretokenize)
  ranks = merge_ranks(merges)
  return encode_ids(data.bytes, ranks) unless pretokenize

  gpt2_chunks(data).flat_map { |chunk| encode_ids(chunk.bytes, ranks) }
end

def decode(ids, merges)
  vocab = (0..255).map { |b| [b] }
  merges.each { |a, b| vocab << (vocab.fetch(a) + vocab.fetch(b)) }
  buffer = ids.flat_map { |id| vocab.fetch(id) }.pack("C*")
  decode_utf8_lossy(buffer)
end

# GPT-2's table that stores every byte as a printable character.
def byte_to_unicode
  extra = 0
  (0..255).map do |b|
    printable = b.between?(33, 126) || b.between?(161, 172) || b.between?(174, 255)
    if printable
      [b].pack("U")
    else
      extra += 1
      [255 + extra].pack("U")
    end
  end
end

def load_gpt2_merges(path)
  lines = File.read(path, encoding: "UTF-8").split("\n", -1)
  lines.shift if lines.first&.start_with?("#version")
  ranks = {}
  lines.each do |line|
    line = line.chomp("\r")
    next if line.empty?

    left, right = line.split(/ /, 2) # exactly one space; split(" ") would be AWK-style
    raise "bad merges.txt line #{line.inspect}" if right.nil?

    ranks["#{left} #{right}"] ||= ranks.size
  end
  ranks
end

def bpe_symbols(symbols, ranks)
  while symbols.length >= 2
    best_rank = nil
    best_index = nil
    symbols.each_cons(2).with_index do |(a, b), i|
      rank = ranks["#{a} #{b}"]
      if rank && (best_rank.nil? || rank < best_rank)
        best_rank = rank
        best_index = i
      end
    end
    break if best_index.nil?

    left = symbols[best_index]
    right = symbols[best_index + 1]
    merged = []
    i = 0
    while i < symbols.length
      if i + 1 < symbols.length && symbols[i] == left && symbols[i + 1] == right
        merged << (left + right)
        i += 2
      else
        merged << symbols[i]
        i += 1
      end
    end
    symbols = merged
  end
  symbols
end

def encode_gpt2(data, vocab_dir)
  vocab = JSON.parse(File.read(File.join(vocab_dir, "vocab.json"), encoding: "UTF-8"))
  ranks = load_gpt2_merges(File.join(vocab_dir, "merges.txt"))
  table = byte_to_unicode
  cache = {}
  gpt2_chunks(data).flat_map do |chunk|
    cache[chunk] ||= bpe_symbols(chunk.bytes.map { |b| table[b] }, ranks).map { |piece|
      vocab.fetch(piece) { raise "token #{piece.inspect} missing from vocab.json" }
    }
  end
end

def read_json(path) = JSON.parse(File.read(path, encoding: "UTF-8"))

def emit(value)
  $stdout.write(JSON.generate(value), "\n")
end

def main
  command, path, *rest = ARGV
  if command.nil? || path.nil?
    warn "usage: your_program.sh <command> <file> [--flag value ...]"
    exit 1
  end
  flags = {}
  rest.each_slice(2) do |name, value|
    abort "Unexpected argument #{name}" unless name.start_with?("--") && value

    flags[name] = value
  end

  case command
  when "bytes"
    emit(File.binread(path).bytes)
  when "top-pair"
    emit(top_pair(read_json(path)))
  when "merge"
    emit(merge(read_json(path), flags.fetch("--pair").split(",").map { Integer(_1) }, FIRST_MERGE_ID))
  when "train"
    emit(train(File.binread(path), Integer(flags.fetch("--num-merges"))))
  when "encode"
    data = File.binread(path)
    if flags.key?("--vocab")
      emit(encode_gpt2(data, flags["--vocab"]))
    else
      emit(encode(data, read_json(flags.fetch("--merges")), flags["--pretokenize"] == "gpt2"))
    end
  when "decode"
    emit(decode(read_json(path), read_json(flags.fetch("--merges"))))
  else
    warn "Unknown command #{command}"
    exit 1
  end
end

main
