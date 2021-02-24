#pragma once

#include <cstddef>
#include <cstdint>
#include <span>
#include <stdexcept>

/**
 * Reads big-endian numbers and SQLite varints out of a run of bytes, moving
 * forward as it goes. Every read is bounds-checked, so a corrupt file throws
 * instead of reading past the end of a page.
 */
class Cursor {
public:
    Cursor(std::span<const std::uint8_t> data, std::size_t position) : data_(data), position_(position) {}

    std::span<const std::uint8_t> data() const {
        return data_;
    }

    std::size_t position() const {
        return position_;
    }

    std::uint8_t u8() {
        if (position_ >= data_.size()) {
            throw std::runtime_error("database disk image is malformed");
        }
        return data_[position_++];
    }

    std::uint16_t u16() {
        // Separate statements, because the operands of | could be evaluated in either order.
        std::uint16_t high = u8();
        return static_cast<std::uint16_t>(high << 8 | u8());
    }

    std::uint32_t u32() {
        std::uint32_t high = u16();
        return high << 16 | u16();
    }

    /** A signed big-endian integer of 1 to 8 bytes, as used in records. */
    std::int64_t signed_int(int bytes) {
        std::int64_t value = static_cast<std::int8_t>(u8()); // the first byte keeps its sign
        for (int i = 1; i < bytes; ++i) {
            value = value << 8 | u8();
        }
        return value;
    }

    /**
     * A varint is 1 to 9 bytes. Each of the first eight bytes gives 7 bits and
     * uses its high bit to say "more follows". A ninth byte, if there is one,
     * gives all 8 of its bits.
     */
    std::int64_t varint() {
        std::uint64_t value = 0;
        for (int i = 0; i < 8; ++i) {
            std::uint8_t b = u8();
            value = value << 7 | (b & 0x7F);
            if ((b & 0x80) == 0) {
                return static_cast<std::int64_t>(value);
            }
        }
        return static_cast<std::int64_t>(value << 8 | u8());
    }

    /** The next length bytes, without copying them. They stay valid as long as the data does. */
    std::span<const std::uint8_t> take(std::size_t length) {
        if (position_ > data_.size() || length > data_.size() - position_) {
            throw std::runtime_error("database disk image is malformed");
        }
        auto bytes = data_.subspan(position_, length);
        position_ += length;
        return bytes;
    }

private:
    std::span<const std::uint8_t> data_;
    std::size_t position_;
};
