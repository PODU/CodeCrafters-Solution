#pragma once

#include <cstdint>
#include <memory>
#include <string>
#include <vector>

#include "common.hpp"

class Config;
class Database;

/// The master's side of replication: handshakes, forwarding writes, and WAIT.
class Replication {
public:
    Replication(Database& db, const Config& config);
    void registerInto(HandlerMap& handlers);

    std::string info() const;

    /// Sends a write to every replica and moves our offset past it.
    void propagate(const Args& command);

    /// Drops a connection from the replica list, if it was on it.
    void forget(Client& client);

    /// Whether a command from our master is REPLCONF GETACK.
    static bool isGetAck(const Args& command);

private:
    Reply replconf(Client& client, const Args& args);
    Reply psync(Client& client);
    Reply waitForReplicas(const Args& args);
    std::int64_t caughtUp(std::int64_t target) const;

    Database& db_;
    bool isReplica_;
    std::vector<std::shared_ptr<Client>> replicas_;

    /// How many bytes we've streamed to replicas since starting up.
    std::int64_t offset_ = 0;
};
