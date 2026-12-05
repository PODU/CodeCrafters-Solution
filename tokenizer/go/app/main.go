package main

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"unicode/utf8"

	"github.com/dlclark/regexp2/v2"
)

const firstMergeID = 256

// GPT-2's split pattern, unchanged from tiktoken's r50k/gpt2 encoding.
// regexp2.None (not RE2) keeps Unicode semantics, so \s matches U+00A0.
var gpt2Split = regexp2.MustCompile(
	`'(?:[sdmt]|ll|ve|re)| ?\p{L}++| ?\p{N}++| ?[^\s\p{L}\p{N}]++|\s++$|\s+(?!\S)|\s`,
	regexp2.None,
)

type pair [2]int

// topPair returns the most frequent neighbouring pair; ties go to the pair
// that appears first. Go map order is random, so first appearance is tracked
// in a slice.
func topPair(ids []int) (pair, bool) {
	counts := map[pair]int{}
	var order []pair
	for i := 0; i+1 < len(ids); i++ {
		p := pair{ids[i], ids[i+1]}
		if counts[p] == 0 {
			order = append(order, p)
		}
		counts[p]++
	}
	var best pair
	bestCount := 0
	for _, p := range order {
		if counts[p] > bestCount {
			best, bestCount = p, counts[p]
		}
	}
	return best, bestCount > 0
}

// merge replaces non-overlapping occurrences of p, scanning left to right.
func merge(ids []int, p pair, newID int) []int {
	out := make([]int, 0, len(ids))
	for i := 0; i < len(ids); {
		if i+1 < len(ids) && ids[i] == p[0] && ids[i+1] == p[1] {
			out = append(out, newID)
			i += 2
		} else {
			out = append(out, ids[i])
			i++
		}
	}
	return out
}

func bytesToIDs(data []byte) []int {
	ids := make([]int, len(data))
	for i, b := range data {
		ids[i] = int(b)
	}
	return ids
}

func train(data []byte, numMerges int) []pair {
	ids := bytesToIDs(data)
	merges := []pair{}
	for i := 0; i < numMerges; i++ {
		p, ok := topPair(ids)
		if !ok {
			break
		}
		ids = merge(ids, p, firstMergeID+i)
		merges = append(merges, p)
	}
	return merges
}

func mergeRanks(merges []pair) map[pair]int {
	ranks := make(map[pair]int, len(merges))
	for rank, p := range merges {
		if _, seen := ranks[p]; !seen {
			ranks[p] = rank
		}
	}
	return ranks
}

// encodeIDs applies learned merges by rank, earliest first, until none applies.
func encodeIDs(ids []int, ranks map[pair]int) []int {
	for len(ids) >= 2 {
		bestRank := -1
		var best pair
		for i := 0; i+1 < len(ids); i++ {
			p := pair{ids[i], ids[i+1]}
			if rank, ok := ranks[p]; ok && (bestRank < 0 || rank < bestRank) {
				best, bestRank = p, rank
			}
		}
		if bestRank < 0 {
			break
		}
		ids = merge(ids, best, firstMergeID+bestRank)
	}
	return ids
}

func gpt2Chunks(text string) ([]string, error) {
	var chunks []string
	m, err := gpt2Split.FindStringMatch(text)
	for m != nil && err == nil {
		chunks = append(chunks, m.String())
		m, err = gpt2Split.FindNextMatch(m)
	}
	return chunks, err
}

func encode(data []byte, merges []pair, pretokenize bool) ([]int, error) {
	ranks := mergeRanks(merges)
	if !pretokenize {
		return encodeIDs(bytesToIDs(data), ranks), nil
	}
	chunks, err := gpt2Chunks(string(data))
	if err != nil {
		return nil, err
	}
	out := []int{}
	for _, chunk := range chunks {
		out = append(out, encodeIDs(bytesToIDs([]byte(chunk)), ranks)...)
	}
	return out, nil
}

func decode(ids []int, merges []pair) (string, error) {
	vocab := make([][]byte, 256, 256+len(merges))
	for b := range vocab {
		vocab[b] = []byte{byte(b)}
	}
	for i, p := range merges {
		if p[0] >= len(vocab) || p[1] >= len(vocab) {
			return "", fmt.Errorf("merge %d refers to an unknown id", i)
		}
		vocab = append(vocab, append(append([]byte{}, vocab[p[0]]...), vocab[p[1]]...))
	}
	var buf []byte
	for _, id := range ids {
		if id < 0 || id >= len(vocab) {
			return "", fmt.Errorf("unknown token id %d", id)
		}
		buf = append(buf, vocab[id]...)
	}
	return decodeUTF8Lossy(buf), nil
}

// decodeUTF8Lossy decodes UTF-8, emitting one U+FFFD per maximal subpart of an
// ill-formed sequence (Unicode chapter 3, "U+FFFD Substitution of Maximal
// Subparts"). Neither ranging over a string nor strings.ToValidUTF8 groups
// invalid bytes this way.
func decodeUTF8Lossy(buf []byte) string {
	var sb strings.Builder
	for i := 0; i < len(buf); {
		b := buf[i]
		var size int
		lo, hi := byte(0x80), byte(0xBF) // allowed range of the second byte
		switch {
		case b < 0x80:
			sb.WriteByte(b)
			i++
			continue
		case b >= 0xC2 && b <= 0xDF:
			size = 2
		case b == 0xE0:
			size, lo = 3, 0xA0
		case b == 0xED:
			size, hi = 3, 0x9F
		case b >= 0xE1 && b <= 0xEF:
			size = 3
		case b == 0xF0:
			size, lo = 4, 0x90
		case b == 0xF4:
			size, hi = 4, 0x8F
		case b >= 0xF1 && b <= 0xF3:
			size = 4
		default: // 0x80-0xC1, 0xF5-0xFF never start a character
			sb.WriteRune(utf8.RuneError)
			i++
			continue
		}
		n := 1
		for ; n < size; n++ {
			if i+n >= len(buf) {
				break
			}
			c := buf[i+n]
			if n == 1 && (c < lo || c > hi) || n > 1 && (c < 0x80 || c > 0xBF) {
				break
			}
		}
		if n == size {
			r, _ := utf8.DecodeRune(buf[i : i+size])
			sb.WriteRune(r)
		} else {
			sb.WriteRune(utf8.RuneError)
		}
		i += n
	}
	return sb.String()
}

// byteToUnicode is GPT-2's table that stores every byte as a printable rune.
func byteToUnicode() [256]string {
	var table [256]string
	extra := 0
	for b := 0; b < 256; b++ {
		if (b >= 33 && b <= 126) || (b >= 161 && b <= 172) || (b >= 174 && b <= 255) {
			table[b] = string(rune(b))
		} else {
			table[b] = string(rune(256 + extra))
			extra++
		}
	}
	return table
}

type symbolPair struct{ left, right string }

func loadGPT2Merges(path string) (map[symbolPair]int, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	lines := strings.Split(string(data), "\n")
	if len(lines) > 0 && strings.HasPrefix(lines[0], "#version") {
		lines = lines[1:]
	}
	ranks := make(map[symbolPair]int, len(lines))
	for _, line := range lines {
		line = strings.TrimSuffix(line, "\r")
		if line == "" {
			continue
		}
		left, right, ok := strings.Cut(line, " ")
		if !ok {
			return nil, fmt.Errorf("bad merges.txt line %q", line)
		}
		p := symbolPair{left, right}
		if _, seen := ranks[p]; !seen {
			ranks[p] = len(ranks)
		}
	}
	return ranks, nil
}

func bpeSymbols(symbols []string, ranks map[symbolPair]int) []string {
	for len(symbols) >= 2 {
		bestRank := -1
		var best symbolPair
		for i := 0; i+1 < len(symbols); i++ {
			p := symbolPair{symbols[i], symbols[i+1]}
			if rank, ok := ranks[p]; ok && (bestRank < 0 || rank < bestRank) {
				best, bestRank = p, rank
			}
		}
		if bestRank < 0 {
			break
		}
		merged := make([]string, 0, len(symbols))
		for i := 0; i < len(symbols); {
			if i+1 < len(symbols) && symbols[i] == best.left && symbols[i+1] == best.right {
				merged = append(merged, best.left+best.right)
				i += 2
			} else {
				merged = append(merged, symbols[i])
				i++
			}
		}
		symbols = merged
	}
	return symbols
}

func encodeGPT2(data []byte, vocabDir string) ([]int, error) {
	var vocab map[string]int
	if err := readJSON(filepath.Join(vocabDir, "vocab.json"), &vocab); err != nil {
		return nil, err
	}
	ranks, err := loadGPT2Merges(filepath.Join(vocabDir, "merges.txt"))
	if err != nil {
		return nil, err
	}
	chunks, err := gpt2Chunks(string(data))
	if err != nil {
		return nil, err
	}
	table := byteToUnicode()
	cache := map[string][]int{}
	out := []int{}
	for _, chunk := range chunks {
		ids, ok := cache[chunk]
		if !ok {
			symbols := make([]string, 0, len(chunk))
			for _, b := range []byte(chunk) {
				symbols = append(symbols, table[b])
			}
			for _, piece := range bpeSymbols(symbols, ranks) {
				id, found := vocab[piece]
				if !found {
					return nil, fmt.Errorf("token %q missing from vocab.json", piece)
				}
				ids = append(ids, id)
			}
			cache[chunk] = ids
		}
		out = append(out, ids...)
	}
	return out, nil
}

func readJSON(path string, v any) error {
	data, err := os.ReadFile(path)
	if err != nil {
		return err
	}
	return json.Unmarshal(data, v)
}

func emit(v any) {
	enc := json.NewEncoder(os.Stdout)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(v); err != nil {
		fail(err)
	}
}

func fail(err error) {
	fmt.Fprintf(os.Stderr, "error: %s\n", err)
	os.Exit(1)
}

func parseFlags(args []string) map[string]string {
	flags := map[string]string{}
	for i := 0; i < len(args); i += 2 {
		if !strings.HasPrefix(args[i], "--") || i+1 >= len(args) {
			fail(fmt.Errorf("unexpected argument %q", args[i]))
		}
		flags[args[i]] = args[i+1]
	}
	return flags
}

func mustReadIDs(path string) []int {
	var ids []int
	if err := readJSON(path, &ids); err != nil {
		fail(err)
	}
	return ids
}

func mustReadMerges(path string) []pair {
	var merges []pair
	if err := readJSON(path, &merges); err != nil {
		fail(err)
	}
	return merges
}

func main() {
	if len(os.Args) < 3 {
		fmt.Fprintf(os.Stderr, "usage: your_program.sh <command> <file> [--flag value ...]\n")
		os.Exit(1)
	}
	command, path := os.Args[1], os.Args[2]
	flags := parseFlags(os.Args[3:])

	switch command {
	case "bytes":
		data, err := os.ReadFile(path)
		if err != nil {
			fail(err)
		}
		emit(bytesToIDs(data))

	case "top-pair":
		p, ok := topPair(mustReadIDs(path))
		if !ok {
			fail(fmt.Errorf("top-pair needs at least two ids"))
		}
		emit(p)

	case "merge":
		left, right, ok := strings.Cut(flags["--pair"], ",")
		a, errA := strconv.Atoi(left)
		b, errB := strconv.Atoi(right)
		if !ok || errA != nil || errB != nil {
			fail(fmt.Errorf("--pair must look like 1,2"))
		}
		emit(merge(mustReadIDs(path), pair{a, b}, firstMergeID))

	case "train":
		data, err := os.ReadFile(path)
		if err != nil {
			fail(err)
		}
		n, err := strconv.Atoi(flags["--num-merges"])
		if err != nil {
			fail(fmt.Errorf("--num-merges must be an integer"))
		}
		emit(train(data, n))

	case "encode":
		data, err := os.ReadFile(path)
		if err != nil {
			fail(err)
		}
		var ids []int
		if dir, ok := flags["--vocab"]; ok {
			ids, err = encodeGPT2(data, dir)
		} else {
			ids, err = encode(data, mustReadMerges(flags["--merges"]), flags["--pretokenize"] == "gpt2")
		}
		if err != nil {
			fail(err)
		}
		emit(ids)

	case "decode":
		text, err := decode(mustReadIDs(path), mustReadMerges(flags["--merges"]))
		if err != nil {
			fail(err)
		}
		emit(text)

	default:
		fmt.Fprintf(os.Stderr, "Unknown command %s\n", command)
		os.Exit(1)
	}
}
