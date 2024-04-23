#pragma once

#include <cstdint>
#include <memory>
#include <mutex>
#include <optional>
#include <string>
#include <string_view>
#include <unordered_map>
#include <vector>

#include "common.hpp"

/**
 * Everything we track about one connection. Always held by shared_ptr, because
 * pub/sub and the replica list keep references to it. Apart from send(), its
 * fields are only touched while holding the database lock.
 */
class Client : public std::enable_shared_from_this<Client> {
public:
    /// fd can be -1 for internal work like replaying the AOF, where nobody's listening.
    /// The client owns the socket and closes it when the last reference goes.
    Client(int fd, bool authenticated);
    ~Client();

    Client(const Client&) = delete;
    Client& operator=(const Client&) = delete;

    /// Safe from any thread: other connections write here too, when they PUBLISH
    /// to a channel we're in or when we're a replica receiving their writes.
    void send(std::string_view bytes);

    bool inTransaction() const { return queuedCommands.has_value(); }
    bool isSubscribed() const { return !channels.empty(); }

    bool authenticated;
    std::string username = "default";

    /// Commands waiting for EXEC. Empty optional when we're not inside MULTI.
    std::optional<std::vector<Args>> queuedCommands;

    /// Set when something sent during MULTI couldn't be queued, which dooms the EXEC.
    bool transactionRejected = false;

    /// Key to the version it had when WATCH was called.
    std::unordered_map<std::string, std::int64_t> watchedVersions;

    /// Subscribed channels, in the order they were joined.
    std::vector<std::string> channels;

    /// For a replica connected to us: how far into our stream it says it has got.
    std::int64_t acknowledgedOffset = 0;

private:
    int fd_;
    std::mutex sendMutex_;
    bool broken_ = false;
};
