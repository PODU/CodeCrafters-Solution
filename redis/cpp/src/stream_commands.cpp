#include "stream_commands.hpp"

#include <algorithm>
#include <cstdint>
#include <limits>
#include <optional>
#include <utility>

#include "resp.hpp"
#include "util.hpp"

namespace {

constexpr StreamId kZeroId{0, 0};
constexpr StreamId kMaxId{std::numeric_limits<std::int64_t>::max(), std::numeric_limits<std::int64_t>::max()};

std::int64_t parsePart(std::string_view text) {
    auto value = tryParseLong(text);
    if (!value || *value < 0) {
        throw CommandError("ERR Invalid stream ID specified as stream command argument");
    }
    return *value;
}

/// Handles the three ways to give an ID: 5-3, 5-* and *.
StreamId nextId(const std::string& requested, StreamId last) {
    StreamId id;
    if (requested == "*") {
        std::int64_t millis = std::max(nowMillis(), last.millis);
        id = StreamId{millis, millis == last.millis ? wrappingAdd(last.sequence, 1) : 0};
    } else {
        std::size_t dash = requested.find('-');
        std::int64_t millis = parsePart(dash == std::string::npos ? std::string_view(requested)
                                                                  : std::string_view(requested).substr(0, dash));
        std::string_view sequence = dash == std::string::npos ? std::string_view("0")
                                                              : std::string_view(requested).substr(dash + 1);
        if (sequence == "*") {
            // Time 0 starts at sequence 1, because 0-0 isn't a valid ID.
            std::int64_t next = millis == last.millis ? wrappingAdd(last.sequence, 1) : (millis == 0 ? 1 : 0);
            id = StreamId{millis, next};
        } else {
            id = StreamId{millis, parsePart(sequence)};
        }
    }

    if (id == kZeroId) {
        throw CommandError("ERR The ID specified in XADD must be greater than 0-0");
    }
    if (id <= last) {
        throw CommandError("ERR The ID specified in XADD is equal or smaller than the target stream top item");
    }
    return id;
}

/// Range ends: - and + for the very start and end, and a bare time means all of its sequences.
StreamId parseBound(const std::string& text, bool isEnd) {
    if (text == "-") {
        return kZeroId;
    }
    if (text == "+") {
        return kMaxId;
    }
    std::size_t dash = text.find('-');
    if (dash == std::string::npos) {
        return StreamId{parsePart(text), isEnd ? std::numeric_limits<std::int64_t>::max() : 0};
    }
    std::int64_t millis = parsePart(std::string_view(text).substr(0, dash));
    std::int64_t sequence = parsePart(std::string_view(text).substr(dash + 1));
    return StreamId{millis, sequence};
}

std::string encode(const StreamEntry& entry) {
    return resp::array({resp::bulk(entry.id.toString()), resp::bulkArray(entry.fields)});
}

}  // namespace

StreamCommands::StreamCommands(Database& db) : db_(db) {}

void StreamCommands::registerInto(HandlerMap& handlers) {
    handlers["XADD"] = [this](Client&, const Args& args) { return add(args); };
    handlers["XRANGE"] = [this](Client&, const Args& args) { return range(args); };
    handlers["XREAD"] = [this](Client&, const Args& args) { return read(args); };
}

Reply StreamCommands::add(const Args& args) {
    const std::string& key = arg(args, 1);
    if (args.size() < 3) {
        throw WrongArgCount();
    }
    std::vector<std::string> fields(args.begin() + 3, args.end());
    if (fields.empty() || fields.size() % 2 != 0) {
        throw WrongArgCount();
    }

    Stream* stream = db_.get<Stream>(key);
    // Work the ID out before creating anything, so a rejected XADD leaves no empty stream behind.
    StreamId id = nextId(args[2], stream ? stream->lastId : kZeroId);
    if (stream == nullptr) {
        stream = &db_.create<Stream>(key);
    }
    stream->entries.push_back(StreamEntry{id, std::move(fields)});
    stream->lastId = id;
    db_.touch(key);
    return resp::bulk(id.toString());
}

Reply StreamCommands::range(const Args& args) {
    const Stream* stream = db_.get<Stream>(arg(args, 1));
    StreamId start = parseBound(arg(args, 2), false);
    StreamId end = parseBound(arg(args, 3), true);
    if (stream == nullptr) {
        return resp::EMPTY_ARRAY;
    }

    std::vector<std::string> matches;
    for (const StreamEntry& entry : stream->entries) {
        if (entry.id >= start && entry.id <= end) {
            matches.push_back(encode(entry));
        }
    }
    return resp::array(matches);
}

/// XREAD [BLOCK ms] [COUNT n] STREAMS key1 key2 ... id1 id2 ...
Reply StreamCommands::read(const Args& args) {
    std::optional<std::int64_t> blockMillis;
    std::int64_t streamsAt = -1;
    for (std::size_t i = 1; i < args.size() && streamsAt < 0; i++) {
        std::string option = toUpper(args[i]);
        if (option == "BLOCK") {
            blockMillis = parseLong(arg(args, ++i));
        } else if (option == "COUNT") {
            i++;  // accepted, but we always return everything
        } else if (option == "STREAMS") {
            streamsAt = static_cast<std::int64_t>(i);
        } else {
            throw CommandError("ERR syntax error");
        }
    }
    std::int64_t remaining = static_cast<std::int64_t>(args.size()) - streamsAt - 1;
    if (streamsAt < 0 || remaining == 0 || remaining % 2 != 0) {
        throw CommandError(
            "ERR Unbalanced 'xread' list of streams: for each stream key an ID must be specified.");
    }

    auto count = static_cast<std::size_t>(remaining / 2);
    auto firstKey = static_cast<std::size_t>(streamsAt + 1);
    std::vector<std::string> keys(args.begin() + static_cast<std::ptrdiff_t>(firstKey),
                                  args.begin() + static_cast<std::ptrdiff_t>(firstKey + count));
    std::vector<StreamId> after;
    for (std::size_t i = 0; i < count; i++) {
        const std::string& id = args[firstKey + count + i];
        // $ means "only what arrives from now on", so pin it to today's last ID.
        if (id == "$") {
            const Stream* stream = db_.get<Stream>(keys[i]);
            after.push_back(stream ? stream->lastId : kZeroId);
        } else {
            after.push_back(parseBound(id, false));
        }
    }

    bool forever = blockMillis && *blockMillis == 0;
    std::int64_t deadline = blockMillis && !forever ? wrappingAdd(nowMillis(), *blockMillis) : 0;
    while (true) {
        std::vector<std::string> found = newEntries(keys, after);
        if (!found.empty()) {
            return resp::array(found);
        }
        if (!blockMillis) {
            return resp::NULL_ARRAY;
        }
        if (forever) {
            db_.waitForever();
            continue;
        }
        std::int64_t wait = deadline - nowMillis();
        if (wait <= 0) {
            return resp::NULL_ARRAY;
        }
        db_.waitFor(wait);
    }
}

std::vector<std::string> StreamCommands::newEntries(const std::vector<std::string>& keys,
                                                    const std::vector<StreamId>& after) {
    std::vector<std::string> result;
    for (std::size_t i = 0; i < keys.size(); i++) {
        const Stream* stream = db_.get<Stream>(keys[i]);
        if (stream == nullptr) {
            continue;
        }
        std::vector<std::string> entries;
        for (const StreamEntry& entry : stream->entries) {
            if (entry.id > after[i]) {
                entries.push_back(encode(entry));
            }
        }
        if (!entries.empty()) {
            result.push_back(resp::array({resp::bulk(keys[i]), resp::array(entries)}));
        }
    }
    return result;
}
