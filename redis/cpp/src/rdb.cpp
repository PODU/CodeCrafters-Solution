#include "rdb.hpp"

#include <cstddef>
#include <cstdint>
#include <fstream>
#include <iterator>
#include <optional>
#include <stdexcept>
#include <string>
#include <system_error>
#include <utility>

#include "database.hpp"
#include "util.hpp"

namespace rdb {
namespace {

constexpr int METADATA = 0xFA;
constexpr int RESIZE_DB = 0xFB;
constexpr int EXPIRE_MILLIS = 0xFC;
constexpr int EXPIRE_SECONDS = 0xFD;
constexpr int SELECT_DB = 0xFE;
constexpr int END = 0xFF;
constexpr int STRING_VALUE = 0x00;

class Parser {
public:
    explicit Parser(std::string_view data) : data_(data) {}

    void readInto(Database& db) {
        std::string_view header = take(9);
        if (!header.starts_with("REDIS")) {
            throw std::runtime_error("not an RDB file");
        }

        std::optional<std::int64_t> expiresAt;
        while (pos_ < data_.size()) {
            int opcode = byte();
            switch (opcode) {
                case METADATA:
                    readString();  // name
                    readString();  // value
                    break;
                case SELECT_DB:
                    readLength();
                    break;
                case RESIZE_DB:
                    readLength();  // how many keys
                    readLength();  // how many of them expire
                    break;
                case EXPIRE_SECONDS:
                    expiresAt = static_cast<std::int64_t>(littleEndian(4)) * 1000;
                    break;
                case EXPIRE_MILLIS:
                    expiresAt = static_cast<std::int64_t>(littleEndian(8));
                    break;
                case END:
                    return;  // a checksum follows, which we don't bother checking
                case STRING_VALUE: {
                    std::string key = readString();
                    std::string value = readString();
                    if (!expiresAt || *expiresAt > nowMillis()) {
                        db.put(key, Value(std::move(value)));
                        db.expireAt(key, expiresAt);
                    }
                    expiresAt.reset();
                    break;
                }
                default:
                    throw std::runtime_error("unsupported RDB value type " + std::to_string(opcode));
            }
        }
    }

private:
    std::string_view take(std::size_t count) {
        if (data_.size() - pos_ < count) {
            throw std::runtime_error("RDB data ends too soon");
        }
        std::string_view part = data_.substr(pos_, count);
        pos_ += count;
        return part;
    }

    int byte() { return static_cast<unsigned char>(take(1)[0]); }

    std::uint64_t littleEndian(int count) {
        std::string_view bytes = take(static_cast<std::size_t>(count));
        std::uint64_t value = 0;
        for (int i = count - 1; i >= 0; i--) {
            value = (value << 8) | static_cast<unsigned char>(bytes[static_cast<std::size_t>(i)]);
        }
        return value;
    }

    /**
     * The top two bits of the first byte say how the length is stored: 6 bits,
     * 14 bits, or a full 4 bytes big-endian. 0b11 means it's not a length at all
     * but one of the special string encodings, which readString deals with.
     */
    std::int64_t readLength() {
        int first = byte();
        switch (first >> 6) {
            case 0:
                return first & 0x3F;
            case 1:
                return ((first & 0x3F) << 8) | byte();
            case 2: {
                std::string_view bytes = take(4);
                std::uint32_t value = 0;
                for (char b : bytes) {
                    value = (value << 8) | static_cast<unsigned char>(b);
                }
                return static_cast<std::int32_t>(value);
            }
            default:
                throw std::runtime_error("expected a length but found encoding " + std::to_string(first & 0x3F));
        }
    }

    std::string readString() {
        if (pos_ >= data_.size()) {
            throw std::runtime_error("RDB data ends too soon");
        }
        int first = static_cast<unsigned char>(data_[pos_]);
        if (first >> 6 == 3) {
            pos_++;
            // Small numbers are stored as little-endian integers rather than text.
            switch (first & 0x3F) {
                case 0:
                    return std::to_string(static_cast<std::int8_t>(littleEndian(1)));
                case 1:
                    return std::to_string(static_cast<std::int16_t>(littleEndian(2)));
                case 2:
                    return std::to_string(static_cast<std::int32_t>(littleEndian(4)));
                default:
                    throw std::runtime_error("LZF-compressed strings aren't supported");
            }
        }
        std::int64_t length = readLength();
        if (length < 0) {
            throw std::runtime_error("negative string length in RDB");
        }
        return std::string(take(static_cast<std::size_t>(length)));
    }

    std::string_view data_;
    std::size_t pos_ = 0;
};

}  // namespace

void loadFile(const std::filesystem::path& file, Database& db) {
    std::error_code error;
    if (!std::filesystem::is_regular_file(file, error)) {
        return;
    }
    std::ifstream in(file, std::ios::binary);
    if (!in) {
        throw std::runtime_error("couldn't open " + file.string());
    }
    std::string data((std::istreambuf_iterator<char>(in)), std::istreambuf_iterator<char>());
    load(data, db);
}

void load(std::string_view data, Database& db) {
    Parser(data).readInto(db);
}

}  // namespace rdb
