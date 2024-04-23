#include "basic_commands.hpp"

#include <algorithm>
#include <bit>
#include <climits>
#include <cstdint>
#include <limits>
#include <optional>
#include <vector>

#include "client.hpp"
#include "config.hpp"
#include "database.hpp"
#include "replication.hpp"
#include "resp.hpp"
#include "util.hpp"

ServerCommands::ServerCommands(const Config& config, Replication& replication)
    : config_(config), replication_(replication) {}

void ServerCommands::registerInto(HandlerMap& handlers) {
    handlers["PING"] = [this](Client& client, const Args& args) { return ping(client, args); };
    handlers["ECHO"] = [](Client&, const Args& args) -> Reply { return resp::bulk(arg(args, 1)); };
    handlers["CONFIG"] = [this](Client&, const Args& args) { return config(args); };
    handlers["INFO"] = [this](Client&, const Args&) -> Reply { return resp::bulk(replication_.info()); };
    // redis-cli asks for command docs when it connects. An empty answer keeps it happy.
    handlers["COMMAND"] = [](Client&, const Args&) -> Reply { return resp::EMPTY_ARRAY; };
}

Reply ServerCommands::ping(Client& client, const Args& args) {
    if (client.isSubscribed()) {
        return resp::bulkArray({"pong", args.size() > 1 ? args[1] : std::string()});
    }
    return args.size() > 1 ? resp::bulk(args[1]) : resp::simple("PONG");
}

Reply ServerCommands::config(const Args& args) {
    if (!equalsIgnoreCase(arg(args, 1), "GET")) {
        throw CommandError("ERR CONFIG subcommand '" + args[1] + "' isn't supported");
    }
    std::vector<std::string> pairs;
    for (std::size_t i = 2; i < args.size(); i++) {
        if (const std::string* value = config_.get(args[i])) {
            pairs.push_back(args[i]);
            pairs.push_back(*value);
        }
    }
    return resp::bulkArray(pairs);
}

StringCommands::StringCommands(Database& db) : db_(db) {}

void StringCommands::registerInto(HandlerMap& handlers) {
    handlers["SET"] = [this](Client&, const Args& args) { return set(args); };
    handlers["GET"] = [this](Client&, const Args& args) -> Reply {
        const std::string* value = db_.get<std::string>(arg(args, 1));
        return value ? resp::bulk(*value) : resp::NULL_BULK;
    };
    handlers["DEL"] = [this](Client&, const Args& args) { return del(args); };
    handlers["INCR"] = [this](Client&, const Args& args) { return incr(args); };
    handlers["TYPE"] = [this](Client&, const Args& args) -> Reply {
        return resp::simple(db_.typeOf(arg(args, 1)));
    };
    handlers["KEYS"] = [this](Client&, const Args& args) { return keys(args); };
}

Reply StringCommands::set(const Args& args) {
    const std::string& key = arg(args, 1);
    std::optional<std::int64_t> deadline;
    for (std::size_t i = 3; i < args.size(); i++) {
        std::string option = toUpper(args[i]);
        if (option == "EX") {
            std::int64_t seconds = parseLong(arg(args, ++i));
            deadline = wrappingAdd(nowMillis(), wrappingMul(seconds, 1000));
        } else if (option == "PX") {
            std::int64_t millis = parseLong(arg(args, ++i));
            deadline = wrappingAdd(nowMillis(), millis);
        } else {
            throw CommandError("ERR syntax error");
        }
    }
    db_.put(key, Value(arg(args, 2)));
    db_.expireAt(key, deadline);
    return resp::OK;
}

Reply StringCommands::del(const Args& args) {
    if (args.size() < 2) {
        throw WrongArgCount();
    }
    std::int64_t removed = 0;
    for (std::size_t i = 1; i < args.size(); i++) {
        if (db_.remove(args[i])) {
            removed++;
        }
    }
    return resp::integer(removed);
}

Reply StringCommands::incr(const Args& args) {
    const std::string& key = arg(args, 1);
    const std::string* current = db_.get<std::string>(key);
    std::int64_t value = 0;
    if (current != nullptr) {
        auto parsed = tryParseLong(*current);
        if (!parsed || *parsed == std::numeric_limits<std::int64_t>::max()) {
            throw CommandError("ERR value is not an integer or out of range");
        }
        value = *parsed;
    }
    value++;
    db_.put(key, Value(std::to_string(value)));
    return resp::integer(value);
}

Reply StringCommands::keys(const Args& args) {
    const std::string& pattern = arg(args, 1);
    std::vector<std::string> matches;
    for (const std::string& key : db_.keys()) {
        if (globMatch(pattern, key)) {
            matches.push_back(key);
        }
    }
    return resp::bulkArray(matches);
}

namespace {

// Real Redis stops at 512MB strings, which is 2^32 bits.
constexpr std::int64_t kMaxBitOffset = (std::int64_t{1} << 32) - 1;

std::int64_t parseOffset(const std::string& text) {
    auto offset = tryParseLong(text);
    if (!offset || *offset < 0 || *offset > kMaxBitOffset) {
        throw CommandError("ERR bit offset is not an integer or out of range");
    }
    return *offset;
}

/// Byte positions count back from the end when negative, then get clamped at 0.
std::int64_t clampIndex(std::int64_t index, std::int64_t length) {
    if (index < 0) {
        index += length;
    }
    return std::max<std::int64_t>(0, std::min<std::int64_t>(index, INT_MAX));
}

int byteAt(const std::string& bytes, std::size_t index) {
    return index < bytes.size() ? static_cast<unsigned char>(bytes[index]) : 0;
}

}  // namespace

BitmapCommands::BitmapCommands(Database& db) : db_(db) {}

void BitmapCommands::registerInto(HandlerMap& handlers) {
    handlers["SETBIT"] = [this](Client&, const Args& args) { return setBit(args); };
    handlers["GETBIT"] = [this](Client&, const Args& args) { return getBit(args); };
    handlers["STRLEN"] = [this](Client&, const Args& args) -> Reply {
        return resp::integer(static_cast<std::int64_t>(bytesOf(arg(args, 1)).size()));
    };
    handlers["BITCOUNT"] = [this](Client&, const Args& args) { return bitCount(args); };
    handlers["BITOP"] = [this](Client&, const Args& args) { return bitOp(args); };
}

std::string BitmapCommands::bytesOf(const std::string& key) {
    const std::string* value = db_.get<std::string>(key);
    return value ? *value : std::string();
}

Reply BitmapCommands::setBit(const Args& args) {
    const std::string& key = arg(args, 1);
    std::int64_t offset = parseOffset(arg(args, 2));
    const std::string& bit = arg(args, 3);
    if (bit != "0" && bit != "1") {
        throw CommandError("ERR bit is not an integer or out of range");
    }

    std::string bytes = bytesOf(key);
    auto index = static_cast<std::size_t>(offset >> 3);
    if (index >= bytes.size()) {
        bytes.resize(index + 1, '\0');  // new bytes come in as zeros
    }
    auto mask = static_cast<unsigned char>(0x80u >> (offset & 7));
    auto current = static_cast<unsigned char>(bytes[index]);
    int previous = (current & mask) != 0 ? 1 : 0;
    if (bit == "1") {
        current = static_cast<unsigned char>(current | mask);
    } else {
        current = static_cast<unsigned char>(current & ~mask);
    }
    bytes[index] = static_cast<char>(current);
    db_.put(key, Value(std::move(bytes)));
    return resp::integer(previous);
}

Reply BitmapCommands::getBit(const Args& args) {
    std::string bytes = bytesOf(arg(args, 1));
    std::int64_t offset = parseOffset(arg(args, 2));
    auto index = static_cast<std::size_t>(offset >> 3);
    if (index >= bytes.size()) {
        return resp::integer(0);
    }
    auto mask = 0x80u >> (offset & 7);
    return resp::integer((static_cast<unsigned char>(bytes[index]) & mask) != 0 ? 1 : 0);
}

Reply BitmapCommands::bitCount(const Args& args) {
    std::string bytes = bytesOf(arg(args, 1));
    auto length = static_cast<std::int64_t>(bytes.size());
    std::int64_t start = 0;
    std::int64_t end = length - 1;
    if (args.size() >= 4) {
        // Byte positions, inclusive, and negative ones count back from the end.
        std::int64_t from = parseLong(args[2]);
        std::int64_t to = parseLong(args[3]);
        start = clampIndex(from, length);
        end = std::min(clampIndex(to, length), length - 1);
    }

    std::int64_t count = 0;
    for (std::int64_t i = start; i <= end; i++) {
        count += std::popcount(static_cast<unsigned char>(bytes[static_cast<std::size_t>(i)]));
    }
    return resp::integer(count);
}

Reply BitmapCommands::bitOp(const Args& args) {
    std::string operation = toUpper(arg(args, 1));
    std::string destination = arg(args, 2);
    if (args.size() <= 3) {
        throw WrongArgCount();
    }
    std::size_t sourceCount = args.size() - 3;
    if (operation == "NOT" && sourceCount != 1) {
        throw CommandError("ERR BITOP NOT must be called with a single source key.");
    }

    std::vector<std::string> inputs;
    std::size_t length = 0;
    for (std::size_t i = 3; i < args.size(); i++) {
        inputs.push_back(bytesOf(args[i]));
        length = std::max(length, inputs.back().size());
    }

    std::string result(length, '\0');
    for (std::size_t i = 0; i < length; i++) {
        // Shorter inputs act as if they were padded out with zero bytes.
        int combined = byteAt(inputs[0], i);
        for (std::size_t j = 1; j < inputs.size(); j++) {
            int b = byteAt(inputs[j], i);
            if (operation == "AND") {
                combined &= b;
            } else if (operation == "OR") {
                combined |= b;
            } else if (operation == "XOR") {
                combined ^= b;
            } else {
                throw CommandError("ERR syntax error");
            }
        }
        result[i] = static_cast<char>(operation == "NOT" ? ~combined : combined);
    }

    if (length == 0) {
        db_.remove(destination);
    } else {
        db_.put(destination, Value(std::move(result)));
        db_.expireAt(destination, std::nullopt);
    }
    return resp::integer(static_cast<std::int64_t>(length));
}
