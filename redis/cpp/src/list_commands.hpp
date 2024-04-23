#pragma once

#include <cstdint>
#include <deque>
#include <functional>
#include <optional>
#include <string>
#include <unordered_map>
#include <utility>
#include <vector>

#include "common.hpp"
#include "database.hpp"

/**
 * Turns Redis-style inclusive start and stop indexes, where negative values
 * count back from the end, into real ones. Nullopt means the range is empty.
 */
std::optional<std::pair<std::int64_t, std::int64_t>> resolveRange(std::int64_t start, std::int64_t stop,
                                                                  std::int64_t length);

class ListCommands {
public:
    using WriteLog = std::function<void(const Args&)>;

    ListCommands(Database& db, WriteLog writeLog);
    void registerInto(HandlerMap& handlers);

private:
    Reply push(const Args& args, bool atFront);
    Reply range(const Args& args);
    Reply pop(const Args& args);
    Reply blockingPop(const Args& args);
    std::vector<std::string> removeFirst(const std::string& key, List& list, std::int64_t count);

    Database& db_;
    WriteLog writeLog_;

    // Clients blocked in BLPOP, per key, in the order they started waiting.
    // Whoever has waited longest gets the next element.
    std::unordered_map<std::string, std::deque<std::uint64_t>> waiting_;
    std::uint64_t nextTicket_ = 1;
};
