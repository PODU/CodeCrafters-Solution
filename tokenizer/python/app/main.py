"""Byte-level BPE tokenizer for the CodeCrafters "Build your own Tokenizer" challenge.

Commands:
    bytes    <text.txt>
    top-pair <ids.json>
    merge    <ids.json> --pair A,B
    train    <corpus.txt> --num-merges N
    encode   <text.txt> --merges merges.json [--pretokenize gpt2]
    encode   <text.txt> --vocab <dir>
    decode   <ids.json> --merges merges.json
"""

import json
import sys

import regex

FIRST_MERGE_ID = 256

# GPT-2's split pattern, from tiktoken's r50k/gpt2 encoding.
GPT2_SPLIT = regex.compile(
    r"""'(?:[sdmt]|ll|ve|re)| ?\p{L}++| ?\p{N}++| ?[^\s\p{L}\p{N}]++|\s++$|\s+(?!\S)|\s"""
)


def top_pair(ids):
    """Most frequent neighbouring pair. Ties go to the pair seen first."""
    counts = {}  # dicts keep insertion order, i.e. first-appearance order
    for pair in zip(ids, ids[1:]):
        counts[pair] = counts.get(pair, 0) + 1
    best, best_count = None, 0
    for pair, count in counts.items():
        if count > best_count:
            best, best_count = pair, count
    return best


def merge(ids, pair, new_id):
    """Replace non-overlapping occurrences of `pair`, scanning left to right."""
    out = []
    i = 0
    while i < len(ids):
        if i + 1 < len(ids) and ids[i] == pair[0] and ids[i + 1] == pair[1]:
            out.append(new_id)
            i += 2
        else:
            out.append(ids[i])
            i += 1
    return out


def train(data, num_merges):
    ids = list(data)
    merges = []
    for i in range(num_merges):
        pair = top_pair(ids)
        if pair is None:
            break
        ids = merge(ids, pair, FIRST_MERGE_ID + i)
        merges.append(list(pair))
    return merges


def encode_ids(ids, ranks):
    """Apply merges by rank (earliest first) until no learned pair is present."""
    while len(ids) >= 2:
        best = None
        best_rank = None
        for pair in zip(ids, ids[1:]):
            rank = ranks.get(pair)
            if rank is not None and (best_rank is None or rank < best_rank):
                best, best_rank = pair, rank
        if best is None:
            break
        ids = merge(ids, best, FIRST_MERGE_ID + best_rank)
    return ids


def merge_ranks(merges):
    return {(pair[0], pair[1]): rank for rank, pair in enumerate(merges)}


def gpt2_chunks(text):
    return [m.group(0) for m in GPT2_SPLIT.finditer(text)]


def encode(data, merges, pretokenize):
    ranks = merge_ranks(merges)
    if not pretokenize:
        return encode_ids(list(data), ranks)
    text = data.decode("utf-8", errors="replace")
    out = []
    for chunk in gpt2_chunks(text):
        out.extend(encode_ids(list(chunk.encode("utf-8")), ranks))
    return out


def decode(ids, merges):
    vocab = [bytes([b]) for b in range(256)]
    for left, right in merges:
        vocab.append(vocab[left] + vocab[right])
    buffer = b"".join(vocab[i] for i in ids)
    # Python's "replace" handler follows Unicode's maximal subpart rule.
    return buffer.decode("utf-8", errors="replace")


def byte_to_unicode():
    """GPT-2's table that stores every byte as a printable character."""
    printable = (
        list(range(ord("!"), ord("~") + 1))
        + list(range(ord("¡"), ord("¬") + 1))
        + list(range(ord("®"), ord("ÿ") + 1))
    )
    table = {b: chr(b) for b in printable}
    extra = 0
    for b in range(256):
        if b not in table:
            table[b] = chr(256 + extra)
            extra += 1
    return table


def load_gpt2_merges(path):
    with open(path, encoding="utf-8", newline="") as f:
        lines = f.read().split("\n")
    if lines and lines[0].startswith("#version"):
        lines = lines[1:]
    ranks = {}
    for line in lines:
        line = line.rstrip("\r")
        if not line:
            continue
        left, right = line.split(" ", 1)
        ranks.setdefault((left, right), len(ranks))
    return ranks


def bpe_symbols(symbols, ranks):
    while len(symbols) >= 2:
        best, best_rank = None, None
        for pair in zip(symbols, symbols[1:]):
            rank = ranks.get(pair)
            if rank is not None and (best_rank is None or rank < best_rank):
                best, best_rank = pair, rank
        if best is None:
            break
        merged = []
        i = 0
        while i < len(symbols):
            if i + 1 < len(symbols) and symbols[i] == best[0] and symbols[i + 1] == best[1]:
                merged.append(best[0] + best[1])
                i += 2
            else:
                merged.append(symbols[i])
                i += 1
        symbols = merged
    return symbols


def encode_gpt2(data, vocab_dir):
    with open(f"{vocab_dir}/vocab.json", encoding="utf-8") as f:
        vocab = json.load(f)
    ranks = load_gpt2_merges(f"{vocab_dir}/merges.txt")
    table = byte_to_unicode()
    cache = {}
    out = []
    for chunk in gpt2_chunks(data.decode("utf-8", errors="replace")):
        ids = cache.get(chunk)
        if ids is None:
            symbols = [table[b] for b in chunk.encode("utf-8")]
            ids = [vocab[piece] for piece in bpe_symbols(symbols, ranks)]
            cache[chunk] = ids
        out.extend(ids)
    return out


def read_bytes(path):
    with open(path, "rb") as f:
        return f.read()


def read_json(path):
    with open(path, encoding="utf-8") as f:
        return json.load(f)


def parse_flags(args):
    flags = {}
    i = 0
    while i < len(args):
        if args[i].startswith("--") and i + 1 < len(args):
            flags[args[i]] = args[i + 1]
            i += 2
        else:
            raise SystemExit(f"Unexpected argument {args[i]}")
    return flags


def emit(value):
    sys.stdout.write(json.dumps(value) + "\n")


def main():
    if len(sys.argv) < 3:
        print("usage: your_program.sh <command> <file> [--flag value ...]", file=sys.stderr)
        sys.exit(1)

    command, path = sys.argv[1], sys.argv[2]
    flags = parse_flags(sys.argv[3:])

    if command == "bytes":
        emit(list(read_bytes(path)))
    elif command == "top-pair":
        emit(list(top_pair(read_json(path))))
    elif command == "merge":
        left, right = (int(x) for x in flags["--pair"].split(","))
        emit(merge(read_json(path), (left, right), FIRST_MERGE_ID))
    elif command == "train":
        emit(train(read_bytes(path), int(flags["--num-merges"])))
    elif command == "encode":
        data = read_bytes(path)
        if "--vocab" in flags:
            emit(encode_gpt2(data, flags["--vocab"]))
        else:
            merges = read_json(flags["--merges"])
            emit(encode(data, merges, flags.get("--pretokenize") == "gpt2"))
    elif command == "decode":
        emit(decode(read_json(path), read_json(flags["--merges"])))
    else:
        print(f"Unknown command {command}", file=sys.stderr)
        sys.exit(1)


if __name__ == "__main__":
    main()
