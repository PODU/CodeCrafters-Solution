#pragma once

// Kafka's primitive types. Everything is big-endian. "Compact" types belong to
// the newer flexible versions: their lengths are unsigned varints holding
// length + 1, so 0 can mean null.

#include <cstddef>
#include <cstdint>
#include <optional>
#include <span>
#include <stdexcept>
#include <string>
#include <string_view>
#include <vector>

using Bytes = std::vector<std::uint8_t>;

// Thrown when a request or log doesn't hold what it should.
struct WireError : std::runtime_error {
    using std::runtime_error::runtime_error;
};

inline std::uint32_t read_be32(const std::uint8_t *p) {
    return (std::uint32_t{p[0]} << 24) | (std::uint32_t{p[1]} << 16) | (std::uint32_t{p[2]} << 8) | std::uint32_t{p[3]};
}

inline std::uint64_t read_be64(const std::uint8_t *p) {
    return (std::uint64_t{read_be32(p)} << 32) | read_be32(p + 4);
}

inline void write_be64(std::uint8_t *p, std::uint64_t v) {
    for (int i = 7; i >= 0; --i) {
        p[i] = static_cast<std::uint8_t>(v);
        v >>= 8;
    }
}

// Reads from a byte range it doesn't own. Running off the end throws WireError.
class WireReader {
public:
    explicit WireReader(std::span<const std::uint8_t> data) : data_(data) {}

    std::int8_t int8() { return static_cast<std::int8_t>(take(1)[0]); }
    std::int16_t int16() { return static_cast<std::int16_t>(be(2)); }
    std::int32_t int32() { return static_cast<std::int32_t>(be(4)); }
    std::int64_t int64() { return static_cast<std::int64_t>(be(8)); }

    std::span<const std::uint8_t> bytes(std::size_t count) { return take(count); }
    Bytes uuid() { return to_bytes(take(16)); }

    // Seven bits per byte, low bits first. The top bit says another byte follows.
    std::uint64_t unsigned_varint() {
        std::uint64_t value = 0;
        for (int shift = 0; shift < 64; shift += 7) {
            std::uint8_t b = take(1)[0];
            value |= std::uint64_t{b & 0x7Fu} << shift;
            if ((b & 0x80) == 0) return value;
        }
        throw WireError("varint is too long");
    }

    // Signed varints are zigzag encoded, so small negative numbers stay small: 0, -1, 1, -2...
    std::int32_t varint() {
        auto raw = static_cast<std::uint32_t>(unsigned_varint());
        return static_cast<std::int32_t>(raw >> 1) ^ -static_cast<std::int32_t>(raw & 1);
    }

    std::int64_t varlong() {
        std::uint64_t raw = unsigned_varint();
        return static_cast<std::int64_t>(raw >> 1) ^ -static_cast<std::int64_t>(raw & 1);
    }

    // The old-style string: an int16 length, -1 for null.
    std::optional<std::string> nullable_string() {
        std::int16_t length = int16();
        if (length < 0) return std::nullopt;
        return to_string(take(static_cast<std::size_t>(length)));
    }

    std::optional<std::string> compact_string() {
        auto bytes = compact_bytes_view();
        if (!bytes) return std::nullopt;
        return to_string(*bytes);
    }

    // COMPACT_RECORDS: raw record batch bytes, possibly null.
    std::optional<std::span<const std::uint8_t>> compact_bytes_view() {
        std::uint64_t raw = unsigned_varint();
        if (raw == 0) return std::nullopt;
        return take(checked_size(raw - 1));
    }

    // Number of elements in a compact array, or -1 for a null one. A count that
    // couldn't possibly fit in what's left (every element takes a byte) is an error.
    std::int32_t compact_array_length() {
        std::uint64_t raw = unsigned_varint();
        if (raw == 0) return -1;
        return static_cast<std::int32_t>(checked_size(raw - 1));
    }

    // Tagged fields are optional extras. We don't use any, so we just step over them.
    void skip_tagged_fields() {
        std::uint64_t count = unsigned_varint();
        for (std::uint64_t i = 0; i < count; ++i) {
            unsigned_varint(); // tag
            take(checked_size(unsigned_varint()));
        }
    }

    std::size_t position() const { return position_; }
    void position(std::size_t position) {
        if (position > data_.size()) throw WireError("position past the end");
        position_ = position;
    }
    std::size_t remaining() const { return data_.size() - position_; }

private:
    std::span<const std::uint8_t> take(std::size_t count) {
        if (count > remaining()) {
            throw WireError("wanted " + std::to_string(count) + " bytes, only " + std::to_string(remaining()) + " left");
        }
        auto span = data_.subspan(position_, count);
        position_ += count;
        return span;
    }

    std::uint64_t be(std::size_t count) {
        std::uint64_t value = 0;
        for (std::uint8_t b : take(count)) value = (value << 8) | b;
        return value;
    }

    std::size_t checked_size(std::uint64_t size) const {
        if (size > remaining()) throw WireError("length " + std::to_string(size) + " runs past the end");
        return static_cast<std::size_t>(size);
    }

    static Bytes to_bytes(std::span<const std::uint8_t> span) { return {span.begin(), span.end()}; }
    static std::string to_string(std::span<const std::uint8_t> span) { return {span.begin(), span.end()}; }

    std::span<const std::uint8_t> data_;
    std::size_t position_ = 0;
};

// Writes Kafka's primitive types. The mirror image of WireReader.
class WireWriter {
public:
    WireWriter &int8(std::int8_t v) { return byte(static_cast<std::uint8_t>(v)); }
    WireWriter &boolean(bool v) { return byte(v ? 1 : 0); }
    WireWriter &int16(std::int16_t v) { return be(static_cast<std::uint16_t>(v), 2); }
    WireWriter &int32(std::int32_t v) { return be(static_cast<std::uint32_t>(v), 4); }
    WireWriter &int64(std::int64_t v) { return be(static_cast<std::uint64_t>(v), 8); }

    WireWriter &bytes(std::span<const std::uint8_t> bytes) {
        out_.insert(out_.end(), bytes.begin(), bytes.end());
        return *this;
    }

    WireWriter &uuid(std::span<const std::uint8_t> uuid) { return bytes(uuid); }

    WireWriter &unsigned_varint(std::uint32_t v) {
        while (v & ~0x7Fu) {
            byte(static_cast<std::uint8_t>((v & 0x7F) | 0x80));
            v >>= 7;
        }
        return byte(static_cast<std::uint8_t>(v));
    }

    WireWriter &compact_string(std::optional<std::string_view> text) {
        if (!text) return unsigned_varint(0);
        unsigned_varint(static_cast<std::uint32_t>(text->size()) + 1);
        out_.insert(out_.end(), text->begin(), text->end());
        return *this;
    }

    // COMPACT_RECORDS. Null and empty are different: null is written as 0, empty as 1.
    WireWriter &compact_bytes(std::optional<std::span<const std::uint8_t>> bytes) {
        if (!bytes) return unsigned_varint(0);
        unsigned_varint(static_cast<std::uint32_t>(bytes->size()) + 1);
        return this->bytes(*bytes);
    }

    template <typename Items, typename WriteItem>
    WireWriter &compact_array(const Items &items, WriteItem write_item) {
        unsigned_varint(static_cast<std::uint32_t>(std::size(items)) + 1);
        for (const auto &item : items) write_item(item);
        return *this;
    }

    WireWriter &compact_int32_array(std::span<const std::int32_t> items) {
        return compact_array(items, [this](std::int32_t i) { int32(i); });
    }

    // An empty set of tagged fields, which ends every flexible-version structure.
    WireWriter &empty_tagged_fields() { return unsigned_varint(0); }

    const Bytes &data() const { return out_; }
    Bytes take() { return std::move(out_); }

private:
    WireWriter &byte(std::uint8_t b) {
        out_.push_back(b);
        return *this;
    }

    WireWriter &be(std::uint64_t v, int count) {
        for (int shift = (count - 1) * 8; shift >= 0; shift -= 8) byte(static_cast<std::uint8_t>(v >> shift));
        return *this;
    }

    Bytes out_;
};
