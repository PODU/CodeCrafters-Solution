#include "list_commands.hpp"

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <iterator>

#include "resp.hpp"
#include "util.hpp"

std::optional<std::pair<std::int64_t, std::int64_t>> resolveRange(std::int64_t start, std::int64_t stop,
                                                                  std::int64_t length) {
    if (start < 0) {
        start = std::max<std::int64_t>(0, length + start);
    }
    if (stop < 0) {
        stop = length + stop;
    }
    stop = std::min(stop, length - 1);
    if (start >= length || start > stop) {
        return std::nullopt;
    }
    return std::make_pair(start, stop);
}

ListCommands::ListCommands(Database& db, WriteLog writeLog) : db_(db), writeLog_(std::move(writeLog)) {}

void ListCommands::registerInto(HandlerMap& handlers) {
    handlers["RPUSH"] = [this](Client&, const Args& args) { return push(args, false); };
    handlers["LPUSH"] = [this](Client&, const Args& args) { return push(args, true); };
    handlers["LRANGE"] = [this](Client&, const Args& args) { return range(args); };
    handlers["LLEN"] = [this](Client&, const Args& args) -> Reply {
        const List* list = db_.get<List>(arg(args, 1));
        return resp::integer(list ? static_cast<std::int64_t>(list->size()) : 0);
    };
    handlers["LPOP"] = [this](Client&, const Args& args) { return pop(args); };
    handlers["BLPOP"] = [this](Client&, const Args& args) { return blockingPop(args); };
}

Reply ListCommands::push(const Args& args, bool atFront) {
    const std::string& key = arg(args, 1);
    if (args.size() < 3) {
        throw WrongArgCount();
    }

    List* list = db_.get<List>(key);
    if (list == nullptr) {
        list = &db_.create<List>(key);
    }
    for (std::size_t i = 2; i < args.size(); i++) {
        if (atFront) {
            list->push_front(args[i]);  // so LPUSH a b c gives c b a, like Redis
        } else {
            list->push_back(args[i]);
        }
    }
    db_.touch(key);
    return resp::integer(static_cast<std::int64_t>(list->size()));
}

Reply ListCommands::range(const Args& args) {
    const List* list = db_.get<List>(arg(args, 1));
    if (list == nullptr) {
        return resp::EMPTY_ARRAY;
    }
    std::int64_t start = parseLong(arg(args, 2));
    std::int64_t stop = parseLong(arg(args, 3));
    auto bounds = resolveRange(start, stop, static_cast<std::int64_t>(list->size()));
    if (!bounds) {
        return resp::EMPTY_ARRAY;
    }
    return resp::bulkArray(list->begin() + bounds->first, list->begin() + bounds->second + 1);
}

Reply ListCommands::pop(const Args& args) {
    const std::string& key = arg(args, 1);
    List* list = db_.get<List>(key);
    if (args.size() < 3) {
        return list ? resp::bulk(removeFirst(key, *list, 1).front()) : resp::NULL_BULK;
    }

    std::int32_t count = parseInt(args[2]);
    if (count < 0) {
        throw CommandError("ERR value is out of range, must be positive");
    }
    return list ? resp::bulkArray(removeFirst(key, *list, count)) : resp::NULL_ARRAY;
}

Reply ListCommands::blockingPop(const Args& args) {
    if (args.size() < 3) {
        throw WrongArgCount();
    }
    const std::vector<std::string> keys(args.begin() + 1, args.end() - 1);
    std::optional<double> seconds = parseDouble(args.back());
    if (!seconds) {
        throw CommandError("ERR timeout is not a float or out of range");
    }
    if (*seconds < 0) {
        throw CommandError("ERR timeout is negative");
    }

    bool forever = *seconds == 0;
    std::int64_t deadline = 0;
    if (!forever) {
        double millis = std::ceil(*seconds * 1000);
        std::int64_t wait = 0;
        if (std::isnan(millis)) {
            wait = 0;
        } else if (millis >= 9.2e18) {
            wait = INT64_MAX;
        } else {
            wait = static_cast<std::int64_t>(millis);
        }
        deadline = wrappingAdd(nowMillis(), wait);
    }

    std::uint64_t ticket = nextTicket_++;
    for (const std::string& key : keys) {
        waiting_[key].push_back(ticket);
    }

    // However we leave (popped, timed out, or a WRONGTYPE thrown), give up our
    // place in line, and let the next client in line have a look.
    struct LeaveQueue {
        ListCommands& self;
        const std::vector<std::string>& keys;
        std::uint64_t ticket;
        ~LeaveQueue() {
            for (const std::string& key : keys) {
                auto it = self.waiting_.find(key);
                if (it == self.waiting_.end()) {
                    continue;
                }
                auto& queue = it->second;
                auto position = std::find(queue.begin(), queue.end(), ticket);
                if (position != queue.end()) {
                    queue.erase(position);
                }
                if (queue.empty()) {
                    self.waiting_.erase(it);
                }
            }
            self.db_.notifyAll();
        }
    } leave{*this, keys, ticket};

    while (true) {
        for (const std::string& key : keys) {
            List* list = db_.get<List>(key);
            if (list != nullptr && waiting_[key].front() == ticket) {
                std::string value = removeFirst(key, *list, 1).front();
                // Replicas and the AOF need a plain pop. Replaying a BLPOP could block them.
                writeLog_(Args{"LPOP", key});
                return resp::bulkArray({key, value});
            }
        }
        if (forever) {
            db_.waitForever();
            continue;
        }
        std::int64_t remaining = deadline - nowMillis();
        if (remaining <= 0) {
            return resp::NULL_ARRAY;
        }
        db_.waitFor(remaining);
    }
}

std::vector<std::string> ListCommands::removeFirst(const std::string& key, List& list, std::int64_t count) {
    auto taken = static_cast<std::size_t>(std::min<std::int64_t>(count, static_cast<std::int64_t>(list.size())));
    std::vector<std::string> values(std::make_move_iterator(list.begin()),
                                    std::make_move_iterator(list.begin() + static_cast<std::ptrdiff_t>(taken)));
    list.erase(list.begin(), list.begin() + static_cast<std::ptrdiff_t>(taken));
    // `list` is gone after remove(), so it isn't touched again below.
    if (list.empty()) {
        db_.remove(key);  // Redis never keeps an empty list around
    } else {
        db_.touch(key);
    }
    return values;
}
