#include "replication.hpp"

#include <algorithm>
#include <cstddef>

#include "client.hpp"
#include "config.hpp"
#include "database.hpp"
#include "resp.hpp"
#include "util.hpp"

namespace {

const std::string kReplicationId = "8371b4fb1155b71f4a04d3e1bc3e18c4a990aeeb";

// A snapshot of an empty database, sent to every new replica. Taken from real Redis 7.2.
constexpr unsigned char kEmptySnapshot[] = {
    0x52, 0x45, 0x44, 0x49, 0x53, 0x30, 0x30, 0x31, 0x31, 0xfa, 0x09, 0x72, 0x65, 0x64, 0x69, 0x73, 0x2d, 0x76,
    0x65, 0x72, 0x05, 0x37, 0x2e, 0x32, 0x2e, 0x30, 0xfa, 0x0a, 0x72, 0x65, 0x64, 0x69, 0x73, 0x2d, 0x62, 0x69,
    0x74, 0x73, 0xc0, 0x40, 0xfa, 0x05, 0x63, 0x74, 0x69, 0x6d, 0x65, 0xc2, 0x6d, 0x08, 0xbc, 0x65, 0xfa, 0x08,
    0x75, 0x73, 0x65, 0x64, 0x2d, 0x6d, 0x65, 0x6d, 0xc2, 0xb0, 0xc4, 0x10, 0x00, 0xfa, 0x08, 0x61, 0x6f, 0x66,
    0x2d, 0x62, 0x61, 0x73, 0x65, 0xc0, 0x00, 0xff, 0xf0, 0x6e, 0x3b, 0xfe, 0xc0, 0xff, 0x5a, 0xa2,
};

std::string emptySnapshot() {
    return std::string(reinterpret_cast<const char*>(kEmptySnapshot), sizeof kEmptySnapshot);
}

const std::string& getAck() {
    static const std::string encoded = resp::bulkArray({"REPLCONF", "GETACK", "*"});
    return encoded;
}

}  // namespace

Replication::Replication(Database& db, const Config& config) : db_(db), isReplica_(config.replicaOf() != nullptr) {}

void Replication::registerInto(HandlerMap& handlers) {
    handlers["REPLCONF"] = [this](Client& client, const Args& args) { return replconf(client, args); };
    handlers["PSYNC"] = [this](Client& client, const Args&) { return psync(client); };
    handlers["WAIT"] = [this](Client&, const Args& args) { return waitForReplicas(args); };
}

std::string Replication::info() const {
    return "# Replication\r\n"
           "role:" + std::string(isReplica_ ? "slave" : "master") + "\r\n" +
           "connected_slaves:" + std::to_string(replicas_.size()) + "\r\n" +
           "master_replid:" + kReplicationId + "\r\n" +
           "master_repl_offset:" + std::to_string(offset_) + "\r\n";
}

Reply Replication::replconf(Client& client, const Args& args) {
    if (equalsIgnoreCase(arg(args, 1), "ACK")) {
        // A replica answering our GETACK. WAIT might be waiting for exactly this.
        client.acknowledgedOffset = parseLong(arg(args, 2));
        db_.notifyAll();
        return std::nullopt;
    }
    return resp::OK;  // listening-port and capa are only informational
}

/// We always do a full resync: say so, then send the whole (empty) snapshot.
Reply Replication::psync(Client& client) {
    replicas_.push_back(client.shared_from_this());
    std::string snapshot = emptySnapshot();
    std::string reply = resp::simple("FULLRESYNC " + kReplicationId + " " + std::to_string(offset_)) + "$" +
                        std::to_string(snapshot.size()) + "\r\n" + snapshot;
    // Sent right here, under the lock, so no propagated write can overtake it.
    client.send(reply);
    return std::nullopt;
}

void Replication::propagate(const Args& command) {
    if (replicas_.empty()) {
        return;
    }
    std::string encoded = resp::bulkArray(command);
    for (const auto& replica : replicas_) {
        replica->send(encoded);
    }
    offset_ += static_cast<std::int64_t>(encoded.size());
}

void Replication::forget(Client& client) {
    auto it = std::find_if(replicas_.begin(), replicas_.end(),
                           [&](const std::shared_ptr<Client>& replica) { return replica.get() == &client; });
    if (it != replicas_.end()) {
        replicas_.erase(it);
    }
}

/// WAIT numreplicas timeout: how many replicas have everything we've sent so far?
Reply Replication::waitForReplicas(const Args& args) {
    std::int64_t wanted = parseInt(arg(args, 1));
    std::int64_t timeoutMillis = parseLong(arg(args, 2));

    // Nothing's been written yet, so every replica is trivially up to date.
    if (offset_ == 0 || replicas_.empty()) {
        return resp::integer(static_cast<std::int64_t>(replicas_.size()));
    }

    std::int64_t target = offset_;
    for (const auto& replica : replicas_) {
        replica->send(getAck());
    }
    offset_ += static_cast<std::int64_t>(getAck().size());

    bool forever = timeoutMillis == 0;
    std::int64_t deadline = forever ? 0 : wrappingAdd(nowMillis(), timeoutMillis);
    while (caughtUp(target) < wanted) {
        if (forever) {
            db_.waitForever();
            continue;
        }
        std::int64_t remaining = deadline - nowMillis();
        if (remaining <= 0) {
            break;
        }
        db_.waitFor(remaining);
    }
    return resp::integer(caughtUp(target));
}

std::int64_t Replication::caughtUp(std::int64_t target) const {
    return std::count_if(replicas_.begin(), replicas_.end(), [&](const std::shared_ptr<Client>& replica) {
        return replica->acknowledgedOffset >= target;
    });
}

bool Replication::isGetAck(const Args& command) {
    return command.size() >= 2 && equalsIgnoreCase(command[0], "REPLCONF") && equalsIgnoreCase(command[1], "GETACK");
}
