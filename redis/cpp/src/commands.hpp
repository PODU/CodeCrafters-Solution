#pragma once

#include <memory>
#include <string_view>

#include "acl.hpp"
#include "aof.hpp"
#include "basic_commands.hpp"
#include "common.hpp"
#include "database.hpp"
#include "list_commands.hpp"
#include "pubsub.hpp"
#include "replication.hpp"
#include "sorted_set_commands.hpp"
#include "stream_commands.hpp"

class Config;

/**
 * Routes each command to its handler, after the checks that apply to all of
 * them: auth, subscribed mode and transactions. Every command runs while
 * holding the database lock, so each one is atomic.
 */
class Commands {
public:
    explicit Commands(const Config& config);

    Commands(const Commands&) = delete;
    Commands& operator=(const Commands&) = delete;

    /// Loads the AOF when it's switched on, and the RDB snapshot otherwise.
    void restorePersistedData();

    /// The snapshot a master sends us after FULLRESYNC.
    void loadSnapshot(std::string_view snapshot);

    /// Runs one command from a client and returns what to send back, if anything.
    Reply handle(Client& client, const Args& args);

    /// Commands from our master: no auth, no transactions, and no reply.
    void executeFromMaster(Client& master, const Args& args);

    /// Cleans up after a connection that has gone away.
    void disconnected(Client& client);

    /// Whether a brand new connection starts out logged in.
    bool passwordlessLogin();

private:
    Reply watch(Client& client, const Args& args);
    Reply exec(Client& client);

    /// Runs a single command. The caller must hold the database lock.
    Reply execute(Client& client, const Args& args);

    /// Hands a write to the AOF and to any replicas.
    void recordWrite(const Args& command);

    const Config& config_;
    Database db_;
    Acl acl_;
    Replication replication_;
    PubSub pubSub_;
    ServerCommands serverCommands_;
    StringCommands stringCommands_;
    BitmapCommands bitmapCommands_;
    ListCommands listCommands_;
    StreamCommands streamCommands_;
    SortedSetCommands sortedSetCommands_;
    GeoCommands geoCommands_;
    HandlerMap handlers_;
    std::unique_ptr<Aof> aof_;

    // While replaying the AOF, writes must not be appended to it all over again.
    bool replaying_ = false;
};
