#include "commands.hpp"

#include <filesystem>
#include <mutex>
#include <string>
#include <unordered_set>

#include "client.hpp"
#include "config.hpp"
#include "rdb.hpp"
#include "resp.hpp"
#include "util.hpp"

namespace {

/// These change data, so they get copied to replicas and the AOF.
const std::unordered_set<std::string> kWrites = {
    "SET", "DEL", "INCR", "RPUSH", "LPUSH", "LPOP", "XADD", "ZADD", "ZREM", "GEOADD", "SETBIT", "BITOP",
};

const std::unordered_set<std::string> kAllowedWhileSubscribed = {
    "SUBSCRIBE", "UNSUBSCRIBE", "PSUBSCRIBE", "PUNSUBSCRIBE", "PING", "QUIT", "RESET",
};

}  // namespace

Commands::Commands(const Config& config)
    : config_(config),
      replication_(db_, config),
      serverCommands_(config, replication_),
      stringCommands_(db_),
      bitmapCommands_(db_),
      listCommands_(db_, [this](const Args& command) { recordWrite(command); }),
      streamCommands_(db_),
      sortedSetCommands_(db_),
      geoCommands_(db_) {
    serverCommands_.registerInto(handlers_);
    stringCommands_.registerInto(handlers_);
    bitmapCommands_.registerInto(handlers_);
    listCommands_.registerInto(handlers_);
    streamCommands_.registerInto(handlers_);
    sortedSetCommands_.registerInto(handlers_);
    geoCommands_.registerInto(handlers_);
    pubSub_.registerInto(handlers_);
    acl_.registerInto(handlers_);
    replication_.registerInto(handlers_);
}

void Commands::restorePersistedData() {
    if (config_.appendOnly()) {
        auto replayer = std::make_shared<Client>(-1, true);
        replaying_ = true;
        aof_ = Aof::open(config_, [&](const Args& command) {
            std::lock_guard<std::mutex> lock(db_.mutex);
            execute(*replayer, command);
        });
        replaying_ = false;
    } else {
        std::lock_guard<std::mutex> lock(db_.mutex);
        rdb::loadFile(std::filesystem::path(*config_.get("dir")) / *config_.get("dbfilename"), db_);
    }
}

void Commands::loadSnapshot(std::string_view snapshot) {
    std::lock_guard<std::mutex> lock(db_.mutex);
    rdb::load(snapshot, db_);
}

bool Commands::passwordlessLogin() {
    std::lock_guard<std::mutex> lock(db_.mutex);
    return acl_.passwordlessLogin();
}

Reply Commands::handle(Client& client, const Args& args) {
    std::unique_lock<std::mutex> lock(db_.mutex);
    std::string name = toUpper(args[0]);

    if (!client.authenticated && name != "AUTH") {
        return resp::error("NOAUTH Authentication required.");
    }
    if (client.isSubscribed() && !kAllowedWhileSubscribed.contains(name)) {
        return resp::error("ERR Can't execute '" + toLower(args[0]) +
                           "': only (P|S)SUBSCRIBE / (P|S)UNSUBSCRIBE / PING / QUIT / RESET are allowed in this context");
    }

    if (name == "MULTI") {
        if (client.inTransaction()) {
            return resp::error("ERR MULTI calls can not be nested");
        }
        client.queuedCommands.emplace();
        client.transactionRejected = false;
        return resp::OK;
    }
    if (name == "EXEC") {
        return exec(client);
    }
    if (name == "DISCARD") {
        if (!client.inTransaction()) {
            return resp::error("ERR DISCARD without MULTI");
        }
        client.queuedCommands.reset();
        client.watchedVersions.clear();
        return resp::OK;
    }
    if (name == "WATCH") {
        return watch(client, args);
    }
    if (name == "UNWATCH") {
        client.watchedVersions.clear();
        return resp::OK;
    }

    if (client.inTransaction()) {
        if (!handlers_.contains(name)) {
            // Redis refuses the whole transaction once a command in it can't even be queued.
            client.transactionRejected = true;
            return resp::error("ERR unknown command '" + args[0] + "'");
        }
        client.queuedCommands->push_back(args);
        return resp::simple("QUEUED");
    }
    return execute(client, args);
}

void Commands::executeFromMaster(Client& master, const Args& args) {
    std::lock_guard<std::mutex> lock(db_.mutex);
    execute(master, args);
}

void Commands::disconnected(Client& client) {
    std::lock_guard<std::mutex> lock(db_.mutex);
    pubSub_.unsubscribeAll(client);
    replication_.forget(client);
}

Reply Commands::watch(Client& client, const Args& args) {
    if (client.inTransaction()) {
        return resp::error("ERR WATCH inside MULTI is not allowed");
    }
    if (args.size() < 2) {
        return resp::error("ERR wrong number of arguments for 'watch' command");
    }
    for (std::size_t i = 1; i < args.size(); i++) {
        client.watchedVersions[args[i]] = db_.version(args[i]);
    }
    return resp::OK;
}

Reply Commands::exec(Client& client) {
    if (!client.inTransaction()) {
        return resp::error("ERR EXEC without MULTI");
    }
    std::vector<Args> queued = std::move(*client.queuedCommands);
    client.queuedCommands.reset();
    if (client.transactionRejected) {
        client.watchedVersions.clear();
        return resp::error("EXECABORT Transaction discarded because of previous errors.");
    }

    // Any change to a watched key since WATCH, even setting it back to the
    // same value, means the transaction was built on stale data.
    bool stale = false;
    for (const auto& [key, version] : client.watchedVersions) {
        if (db_.version(key) != version) {
            stale = true;
        }
    }
    client.watchedVersions.clear();
    if (stale) {
        return resp::NULL_ARRAY;
    }

    std::vector<std::string> replies;
    for (const Args& command : queued) {
        Reply reply = execute(client, command);
        replies.push_back(reply ? std::move(*reply) : resp::NULL_BULK);
    }
    return resp::array(replies);
}

Reply Commands::execute(Client& client, const Args& args) {
    std::string name = toUpper(args[0]);
    auto handler = handlers_.find(name);
    if (handler == handlers_.end()) {
        return resp::error("ERR unknown command '" + args[0] + "'");
    }

    Reply reply;
    try {
        reply = handler->second(client, args);
    } catch (const CommandError& e) {
        return resp::error(e.what());
    } catch (const WrongArgCount&) {
        return resp::error("ERR wrong number of arguments for '" + toLower(name) + "' command");
    } catch (const NotAnInteger&) {
        return resp::error("ERR value is not an integer or out of range");
    }

    if (kWrites.contains(name) && !resp::isError(reply)) {
        recordWrite(args);
    }
    return reply;
}

void Commands::recordWrite(const Args& command) {
    if (replaying_) {
        return;
    }
    if (aof_) {
        aof_->append(command);
    }
    replication_.propagate(command);
}
