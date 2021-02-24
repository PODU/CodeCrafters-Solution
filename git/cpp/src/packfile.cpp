#include "packfile.hpp"

#include <memory>
#include <optional>
#include <stdexcept>
#include <unordered_map>
#include <utility>
#include <vector>

namespace git::packfile {

namespace {

constexpr int kOfsDelta = 6;  // the base is given as a distance back in the pack
constexpr int kRefDelta = 7;  // the base is given by its hash
constexpr const char* kTypeNames[] = {nullptr, "commit", "tree", "blob", "tag"};

struct Resolved {
    std::string type;
    std::string content;
};

struct PendingDelta {
    std::size_t offset;
    std::optional<std::string> base_hash;  // REF_DELTA
    std::size_t base_offset;               // OFS_DELTA
    std::string delta;
};

class Reader {
public:
    explicit Reader(std::string_view pack, std::size_t position) : pack_(pack), position_(position) {}

    std::size_t position() const { return position_; }

    unsigned char byte() {
        if (position_ >= pack_.size()) {
            throw std::runtime_error("pack ended in the middle of an object");
        }
        return static_cast<unsigned char>(pack_[position_++]);
    }

    std::string_view bytes(std::size_t count) {
        if (position_ + count > pack_.size()) {
            throw std::runtime_error("pack ended in the middle of an object");
        }
        std::string_view slice = pack_.substr(position_, count);
        position_ += count;
        return slice;
    }

    // The OFS_DELTA distance has its own varint flavour: each continuation adds
    // one before shifting, so that no two encodings mean the same number.
    std::size_t offset_distance() {
        unsigned char b = byte();
        std::size_t distance = b & 0x7F;
        while (b & 0x80) {
            b = byte();
            distance = ((distance + 1) << 7) | (b & 0x7F);
        }
        return distance;
    }

    // Inflates the zlib stream at the current position, and moves past exactly the bytes it used.
    std::string inflate(std::size_t expected_size) {
        std::size_t consumed = 0;
        std::string output = zlib_inflate(pack_.substr(position_), &consumed);
        if (output.size() != expected_size) {
            throw std::runtime_error("object in pack has the wrong size");
        }
        position_ += consumed;
        return output;
    }

private:
    std::string_view pack_;
    std::size_t position_;
};

// A plain little-endian varint, as used for the two sizes at the start of a delta.
std::size_t read_size(std::string_view data, std::size_t& cursor) {
    std::size_t value = 0;
    int shift = 0;
    unsigned char b;
    do {
        if (cursor >= data.size()) {
            throw std::runtime_error("delta is truncated");
        }
        b = static_cast<unsigned char>(data[cursor++]);
        value |= static_cast<std::size_t>(b & 0x7F) << shift;
        shift += 7;
    } while (b & 0x80);
    return value;
}

}  // namespace

std::uint32_t unpack_into(std::string_view pack, const Repository& repository) {
    if (pack.size() < 12 || pack.substr(0, 4) != "PACK") {
        throw std::runtime_error("server didn't send a packfile");
    }
    std::uint32_t count = 0;
    for (std::size_t i = 8; i < 12; i++) {
        count = (count << 8) | static_cast<unsigned char>(pack[i]);
    }
    Reader reader(pack, 12);

    std::unordered_map<std::size_t, std::shared_ptr<Resolved>> by_offset;
    std::unordered_map<std::string, std::shared_ptr<Resolved>> by_hash;
    std::vector<PendingDelta> pending;

    for (std::uint32_t i = 0; i < count; i++) {
        const std::size_t offset = reader.position();
        const unsigned char first = reader.byte();
        const int type = (first >> 4) & 0x07;
        // The size is a varint whose first 4 bits share a byte with the type.
        std::size_t size = first & 0x0F;
        int shift = 4;
        unsigned char b = first;
        while (b & 0x80) {
            b = reader.byte();
            size |= static_cast<std::size_t>(b & 0x7F) << shift;
            shift += 7;
        }

        if (type == kOfsDelta) {
            const std::size_t distance = reader.offset_distance();
            if (distance > offset) {
                throw std::runtime_error("delta base is before the start of the pack");
            }
            std::string delta = reader.inflate(size);
            pending.push_back(PendingDelta{offset, std::nullopt, offset - distance, std::move(delta)});
        } else if (type == kRefDelta) {
            std::string base_hash = to_hex(reader.bytes(20));
            std::string delta = reader.inflate(size);
            pending.push_back(PendingDelta{offset, std::move(base_hash), 0, std::move(delta)});
        } else if (type >= 1 && type <= 4) {
            auto object = std::make_shared<Resolved>(Resolved{kTypeNames[type], reader.inflate(size)});
            by_offset[offset] = object;
            by_hash[repository.write(object->type, object->content)] = object;
        } else {
            throw std::runtime_error("unknown object type " + std::to_string(type) + " in pack");
        }
    }

    // A delta's base may itself be a delta, so keep going until nothing more can be resolved.
    while (!pending.empty()) {
        std::vector<PendingDelta> still_waiting;
        for (PendingDelta& delta : pending) {
            std::shared_ptr<Resolved> base;
            if (delta.base_hash) {
                if (auto found = by_hash.find(*delta.base_hash); found != by_hash.end()) {
                    base = found->second;
                } else {
                    try {
                        GitObject stored = repository.read(*delta.base_hash);
                        base = std::make_shared<Resolved>(Resolved{std::move(stored.type), std::move(stored.content)});
                    } catch (const std::exception&) {
                        // not here yet; maybe a later pass has it
                    }
                }
            } else if (auto found = by_offset.find(delta.base_offset); found != by_offset.end()) {
                base = found->second;
            }
            if (!base) {
                still_waiting.push_back(std::move(delta));
                continue;
            }
            auto object = std::make_shared<Resolved>(Resolved{base->type, apply_delta(base->content, delta.delta)});
            by_offset[delta.offset] = object;
            by_hash[repository.write(object->type, object->content)] = object;
        }
        if (still_waiting.size() == pending.size()) {
            throw std::runtime_error(std::to_string(still_waiting.size()) + " delta(s) in the pack have no base object");
        }
        pending = std::move(still_waiting);
    }
    return count;
}

std::string apply_delta(std::string_view base, std::string_view delta) {
    std::size_t i = 0;
    const std::size_t base_size = read_size(delta, i);
    const std::size_t result_size = read_size(delta, i);
    if (base_size != base.size()) {
        throw std::runtime_error("delta expects a base of " + std::to_string(base_size) + " bytes, got " +
                                 std::to_string(base.size()));
    }

    std::string result;
    result.reserve(result_size);
    auto next = [&]() -> std::size_t {
        if (i >= delta.size()) {
            throw std::runtime_error("delta is truncated");
        }
        return static_cast<unsigned char>(delta[i++]);
    };
    while (i < delta.size()) {
        const std::size_t instruction = next();
        if (instruction & 0x80) {
            // Copy. The low 4 bits say which offset bytes follow, the next 3 which size bytes.
            std::size_t offset = 0;
            std::size_t size = 0;
            for (int bit = 0; bit < 4; bit++) {
                if (instruction & (1u << bit)) {
                    offset |= next() << (8 * bit);
                }
            }
            for (int bit = 0; bit < 3; bit++) {
                if (instruction & (1u << (4 + bit))) {
                    size |= next() << (8 * bit);
                }
            }
            if (size == 0) {
                size = 0x10000;  // zero means 64 KiB, the one size that doesn't fit in the bits
            }
            if (offset + size > base.size()) {
                throw std::runtime_error("delta copies past the end of its base");
            }
            result.append(base.substr(offset, size));
        } else if (instruction != 0) {
            // Insert the next `instruction` bytes of the delta as they are.
            if (i + instruction > delta.size()) {
                throw std::runtime_error("delta is truncated");
            }
            result.append(delta.substr(i, instruction));
            i += instruction;
        } else {
            throw std::runtime_error("delta contains a reserved zero instruction");
        }
    }
    if (result.size() != result_size) {
        throw std::runtime_error("delta produced " + std::to_string(result.size()) + " bytes, expected " +
                                 std::to_string(result_size));
    }
    return result;
}

}  // namespace git::packfile
