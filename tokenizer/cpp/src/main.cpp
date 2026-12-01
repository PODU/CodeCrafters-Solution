// Byte-level BPE tokenizer for the CodeCrafters "Build your own Tokenizer" challenge.

#include <array>
#include <cstdint>
#include <cstdlib>
#include <fstream>
#include <iostream>
#include <iterator>
#include <map>
#include <memory>
#include <sstream>
#include <stdexcept>
#include <string>
#include <unordered_map>
#include <utility>
#include <vector>

#include <nlohmann/json.hpp>
#include <pcre2.h>

using json = nlohmann::json;
using Pair = std::array<int, 2>;

namespace {

constexpr int kFirstMergeId = 256;

// GPT-2's split pattern, unchanged from tiktoken's r50k/gpt2 encoding.
const char *kGpt2Pattern =
    R"('(?:[sdmt]|ll|ve|re)| ?\p{L}++| ?\p{N}++| ?[^\s\p{L}\p{N}]++|\s++$|\s+(?!\S)|\s)";

uint64_t pair_key(int a, int b) { return (static_cast<uint64_t>(a) << 32) | static_cast<uint32_t>(b); }

// Most frequent neighbouring pair; ties go to the pair that appears first.
// Returns false when there is no pair at all.
bool top_pair(const std::vector<int> &ids, Pair &best) {
    std::unordered_map<uint64_t, int> counts;
    std::vector<Pair> order;  // pairs in order of first appearance
    for (size_t i = 0; i + 1 < ids.size(); i++) {
        int &count = counts[pair_key(ids[i], ids[i + 1])];
        if (count++ == 0) order.push_back({ids[i], ids[i + 1]});
    }
    int best_count = 0;
    for (const Pair &p : order) {
        int count = counts[pair_key(p[0], p[1])];
        if (count > best_count) {
            best = p;
            best_count = count;
        }
    }
    return best_count > 0;
}

// Replaces non-overlapping occurrences of p, scanning left to right.
std::vector<int> merge(const std::vector<int> &ids, const Pair &p, int new_id) {
    std::vector<int> out;
    out.reserve(ids.size());
    for (size_t i = 0; i < ids.size();) {
        if (i + 1 < ids.size() && ids[i] == p[0] && ids[i + 1] == p[1]) {
            out.push_back(new_id);
            i += 2;
        } else {
            out.push_back(ids[i++]);
        }
    }
    return out;
}

std::vector<int> bytes_to_ids(const std::string &data) {
    std::vector<int> ids;
    ids.reserve(data.size());
    for (unsigned char c : data) ids.push_back(c);
    return ids;
}

std::vector<Pair> train(const std::string &data, int num_merges) {
    std::vector<int> ids = bytes_to_ids(data);
    std::vector<Pair> merges;
    for (int i = 0; i < num_merges; i++) {
        Pair p;
        if (!top_pair(ids, p)) break;
        ids = merge(ids, p, kFirstMergeId + i);
        merges.push_back(p);
    }
    return merges;
}

std::unordered_map<uint64_t, int> merge_ranks(const std::vector<Pair> &merges) {
    std::unordered_map<uint64_t, int> ranks;
    for (size_t rank = 0; rank < merges.size(); rank++) {
        ranks.emplace(pair_key(merges[rank][0], merges[rank][1]), static_cast<int>(rank));
    }
    return ranks;
}

// Applies learned merges by rank, earliest first, until none applies.
std::vector<int> encode_ids(std::vector<int> ids, const std::unordered_map<uint64_t, int> &ranks) {
    while (ids.size() >= 2) {
        int best_rank = -1;
        Pair best{0, 0};
        for (size_t i = 0; i + 1 < ids.size(); i++) {
            auto it = ranks.find(pair_key(ids[i], ids[i + 1]));
            if (it != ranks.end() && (best_rank < 0 || it->second < best_rank)) {
                best_rank = it->second;
                best = {ids[i], ids[i + 1]};
            }
        }
        if (best_rank < 0) break;
        ids = merge(ids, best, kFirstMergeId + best_rank);
    }
    return ids;
}

// Decodes UTF-8, replacing each maximal subpart of an ill-formed sequence with
// one U+FFFD (Unicode chapter 3). Valid characters are copied as their bytes;
// U+FFFD is the 3 bytes EF BF BD. The result is always valid UTF-8.
std::string decode_utf8_lossy(const std::string &buf) {
    static const char kReplacement[] = "\xEF\xBF\xBD";
    std::string out;
    out.reserve(buf.size());
    size_t i = 0;
    while (i < buf.size()) {
        unsigned char b = buf[i];
        if (b < 0x80) {
            out.push_back(static_cast<char>(b));
            i++;
            continue;
        }
        size_t size;
        unsigned char lo = 0x80, hi = 0xBF;  // allowed range for the second byte
        if (b >= 0xC2 && b <= 0xDF) size = 2;
        else if (b == 0xE0) { size = 3; lo = 0xA0; }
        else if (b == 0xED) { size = 3; hi = 0x9F; }
        else if (b >= 0xE1 && b <= 0xEF) size = 3;
        else if (b == 0xF0) { size = 4; lo = 0x90; }
        else if (b == 0xF4) { size = 4; hi = 0x8F; }
        else if (b >= 0xF1 && b <= 0xF3) size = 4;
        else {
            out += kReplacement;
            i++;
            continue;
        }
        size_t n = 1;
        for (; n < size && i + n < buf.size(); n++) {
            unsigned char c = buf[i + n];
            bool ok = n == 1 ? (c >= lo && c <= hi) : (c >= 0x80 && c <= 0xBF);
            if (!ok) break;
        }
        if (n == size) out.append(buf, i, size);
        else out += kReplacement;
        i += n;
    }
    return out;
}

class Gpt2Splitter {
public:
    Gpt2Splitter() {
        int error_code;
        PCRE2_SIZE error_offset;
        code_ = pcre2_compile(reinterpret_cast<PCRE2_SPTR>(kGpt2Pattern), PCRE2_ZERO_TERMINATED,
                              PCRE2_UTF | PCRE2_UCP, &error_code, &error_offset, nullptr);
        if (!code_) {
            PCRE2_UCHAR message[256];
            pcre2_get_error_message(error_code, message, sizeof(message));
            throw std::runtime_error(std::string("pcre2_compile: ") + reinterpret_cast<char *>(message));
        }
        // Optional speedup; pcre2_match falls back to the interpreter if JIT is unavailable.
        pcre2_jit_compile(code_, PCRE2_JIT_COMPLETE);
        match_data_ = pcre2_match_data_create_from_pattern(code_, nullptr);
    }
    ~Gpt2Splitter() {
        pcre2_match_data_free(match_data_);
        pcre2_code_free(code_);
    }
    Gpt2Splitter(const Gpt2Splitter &) = delete;
    Gpt2Splitter &operator=(const Gpt2Splitter &) = delete;

    // `text` must be valid UTF-8 (e.g. from decode_utf8_lossy). It is not re-checked: PCRE2
    // would otherwise validate the whole subject on every match, which is quadratic.
    std::vector<std::string> split(const std::string &text) const {
        std::vector<std::string> chunks;
        auto subject = reinterpret_cast<PCRE2_SPTR>(text.data());
        PCRE2_SIZE offset = 0;
        while (offset < text.size()) {
            int rc = pcre2_match(code_, subject, text.size(), offset, PCRE2_NO_UTF_CHECK, match_data_, nullptr);
            if (rc == PCRE2_ERROR_NOMATCH) break;
            if (rc < 0) throw std::runtime_error("pcre2_match failed with code " + std::to_string(rc));
            PCRE2_SIZE *ovector = pcre2_get_ovector_pointer(match_data_);
            if (ovector[1] == ovector[0]) {  // can't happen with this pattern; avoid looping
                offset = ovector[1] + 1;
                continue;
            }
            chunks.emplace_back(text, ovector[0], ovector[1] - ovector[0]);
            offset = ovector[1];
        }
        return chunks;
    }

private:
    pcre2_code *code_ = nullptr;
    pcre2_match_data *match_data_ = nullptr;
};

std::vector<int> encode(const std::string &data, const std::vector<Pair> &merges, bool pretokenize) {
    auto ranks = merge_ranks(merges);
    if (!pretokenize) return encode_ids(bytes_to_ids(data), ranks);
    Gpt2Splitter splitter;
    std::vector<int> out;
    for (const std::string &chunk : splitter.split(decode_utf8_lossy(data))) {
        std::vector<int> ids = encode_ids(bytes_to_ids(chunk), ranks);
        out.insert(out.end(), ids.begin(), ids.end());
    }
    return out;
}

std::string decode(const std::vector<int> &ids, const std::vector<Pair> &merges) {
    std::vector<std::string> vocab;
    vocab.reserve(256 + merges.size());
    for (int b = 0; b < 256; b++) vocab.emplace_back(1, static_cast<char>(b));
    for (const Pair &m : merges) vocab.push_back(vocab.at(m[0]) + vocab.at(m[1]));
    std::string buf;
    for (int id : ids) buf += vocab.at(id);
    return decode_utf8_lossy(buf);
}

std::string encode_code_point(uint32_t cp) {
    std::string s;
    if (cp < 0x80) {
        s += static_cast<char>(cp);
    } else if (cp < 0x800) {
        s += static_cast<char>(0xC0 | (cp >> 6));
        s += static_cast<char>(0x80 | (cp & 0x3F));
    } else {
        s += static_cast<char>(0xE0 | (cp >> 12));
        s += static_cast<char>(0x80 | ((cp >> 6) & 0x3F));
        s += static_cast<char>(0x80 | (cp & 0x3F));
    }
    return s;
}

// GPT-2's table that stores every byte as a printable character (UTF-8 encoded).
std::array<std::string, 256> byte_to_unicode() {
    std::array<std::string, 256> table;
    int extra = 0;
    for (int b = 0; b < 256; b++) {
        bool printable = (b >= 33 && b <= 126) || (b >= 161 && b <= 172) || (b >= 174 && b <= 255);
        table[b] = encode_code_point(printable ? b : 256 + extra++);
    }
    return table;
}

std::string read_file(const std::string &path) {
    std::ifstream file(path, std::ios::binary);
    if (!file) throw std::runtime_error("cannot open " + path);
    return std::string((std::istreambuf_iterator<char>(file)), std::istreambuf_iterator<char>());
}

std::unordered_map<std::string, int> load_gpt2_merges(const std::string &path) {
    std::istringstream in(read_file(path));
    std::unordered_map<std::string, int> ranks;
    std::string line;
    bool first = true;
    while (std::getline(in, line)) {
        if (!line.empty() && line.back() == '\r') line.pop_back();
        if (first) {
            first = false;
            if (line.compare(0, 8, "#version") == 0) continue;
        }
        if (line.empty()) continue;
        size_t space = line.find(' ');
        if (space == std::string::npos) throw std::runtime_error("bad merges.txt line: " + line);
        // Keys keep the single space separator: "left right". Symbols never contain U+0020.
        ranks.emplace(line, static_cast<int>(ranks.size()));
    }
    return ranks;
}

std::vector<std::string> bpe_symbols(std::vector<std::string> symbols,
                                     const std::unordered_map<std::string, int> &ranks) {
    while (symbols.size() >= 2) {
        int best_rank = -1;
        size_t best_index = 0;
        for (size_t i = 0; i + 1 < symbols.size(); i++) {
            auto it = ranks.find(symbols[i] + " " + symbols[i + 1]);
            if (it != ranks.end() && (best_rank < 0 || it->second < best_rank)) {
                best_rank = it->second;
                best_index = i;
            }
        }
        if (best_rank < 0) break;
        const std::string left = symbols[best_index], right = symbols[best_index + 1];
        std::vector<std::string> merged;
        merged.reserve(symbols.size());
        for (size_t i = 0; i < symbols.size();) {
            if (i + 1 < symbols.size() && symbols[i] == left && symbols[i + 1] == right) {
                merged.push_back(left + right);
                i += 2;
            } else {
                merged.push_back(symbols[i++]);
            }
        }
        symbols = std::move(merged);
    }
    return symbols;
}

std::vector<int> encode_gpt2(const std::string &data, const std::string &vocab_dir) {
    json vocab_json = json::parse(read_file(vocab_dir + "/vocab.json"));
    std::unordered_map<std::string, int> vocab;
    vocab.reserve(vocab_json.size());
    for (auto it = vocab_json.begin(); it != vocab_json.end(); ++it) vocab.emplace(it.key(), it.value().get<int>());
    auto ranks = load_gpt2_merges(vocab_dir + "/merges.txt");
    auto table = byte_to_unicode();

    Gpt2Splitter splitter;
    std::unordered_map<std::string, std::vector<int>> cache;
    std::vector<int> out;
    for (const std::string &chunk : splitter.split(decode_utf8_lossy(data))) {
        auto cached = cache.find(chunk);
        if (cached == cache.end()) {
            std::vector<std::string> symbols;
            for (unsigned char c : chunk) symbols.push_back(table[c]);
            std::vector<int> ids;
            for (const std::string &piece : bpe_symbols(std::move(symbols), ranks)) {
                auto found = vocab.find(piece);
                if (found == vocab.end()) throw std::runtime_error("token missing from vocab.json: " + piece);
                ids.push_back(found->second);
            }
            cached = cache.emplace(chunk, std::move(ids)).first;
        }
        out.insert(out.end(), cached->second.begin(), cached->second.end());
    }
    return out;
}

json read_json(const std::string &path) { return json::parse(read_file(path)); }

std::vector<Pair> read_merges(const std::string &path) {
    std::vector<Pair> merges;
    for (const json &p : read_json(path)) merges.push_back({p.at(0).get<int>(), p.at(1).get<int>()});
    return merges;
}

const std::string &flag(const std::map<std::string, std::string> &flags, const std::string &name) {
    auto it = flags.find(name);
    if (it == flags.end()) throw std::runtime_error("missing " + name);
    return it->second;
}

int run(int argc, char *argv[]) {
    if (argc < 3) {
        std::cerr << "usage: your_program.sh <command> <file> [--flag value ...]\n";
        return EXIT_FAILURE;
    }
    std::string command = argv[1], path = argv[2];
    std::map<std::string, std::string> flags;
    for (int i = 3; i < argc; i += 2) {
        std::string name = argv[i];
        if (name.compare(0, 2, "--") != 0 || i + 1 >= argc) throw std::runtime_error("unexpected argument " + name);
        flags[name] = argv[i + 1];
    }

    json result;
    if (command == "bytes") {
        result = bytes_to_ids(read_file(path));
    } else if (command == "top-pair") {
        Pair p;
        if (!top_pair(read_json(path).get<std::vector<int>>(), p)) {
            throw std::runtime_error("top-pair needs at least two ids");
        }
        result = p;
    } else if (command == "merge") {
        const std::string &spec = flag(flags, "--pair");
        size_t comma = spec.find(',');
        if (comma == std::string::npos) throw std::runtime_error("--pair must look like 1,2");
        Pair p{std::stoi(spec.substr(0, comma)), std::stoi(spec.substr(comma + 1))};
        result = merge(read_json(path).get<std::vector<int>>(), p, kFirstMergeId);
    } else if (command == "train") {
        result = train(read_file(path), std::stoi(flag(flags, "--num-merges")));
    } else if (command == "encode") {
        std::string data = read_file(path);
        if (flags.count("--vocab")) {
            result = encode_gpt2(data, flags["--vocab"]);
        } else {
            bool pretokenize = flags.count("--pretokenize") && flags["--pretokenize"] == "gpt2";
            result = encode(data, read_merges(flag(flags, "--merges")), pretokenize);
        }
    } else if (command == "decode") {
        result = decode(read_json(path).get<std::vector<int>>(), read_merges(flag(flags, "--merges")));
    } else {
        std::cerr << "Unknown command " << command << "\n";
        return EXIT_FAILURE;
    }
    std::cout << result.dump() << "\n";
    return EXIT_SUCCESS;
}

}  // namespace

int main(int argc, char *argv[]) {
    std::cout << std::unitbuf;
    std::cerr << std::unitbuf;
    try {
        return run(argc, argv);
    } catch (const std::exception &e) {
        std::cerr << "error: " << e.what() << "\n";
        return EXIT_FAILURE;
    }
}
