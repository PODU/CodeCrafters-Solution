#include "pubsub.hpp"

#include <algorithm>
#include <cstdint>

#include "client.hpp"
#include "resp.hpp"

namespace {

std::string confirmation(const std::string& kind, const std::string& channel, const Client& client) {
    return resp::array({resp::bulk(kind), resp::bulk(channel),
                        resp::integer(static_cast<std::int64_t>(client.channels.size()))});
}

}  // namespace

void PubSub::registerInto(HandlerMap& handlers) {
    handlers["SUBSCRIBE"] = [this](Client& client, const Args& args) { return subscribe(client, args); };
    handlers["UNSUBSCRIBE"] = [this](Client& client, const Args& args) { return unsubscribe(client, args); };
    handlers["PUBLISH"] = [this](Client&, const Args& args) { return publish(args); };
}

/// One confirmation per channel, all sent back together.
Reply PubSub::subscribe(Client& client, const Args& args) {
    if (args.size() < 2) {
        throw WrongArgCount();
    }
    std::string confirmations;
    for (std::size_t i = 1; i < args.size(); i++) {
        const std::string& channel = args[i];
        if (std::find(client.channels.begin(), client.channels.end(), channel) == client.channels.end()) {
            client.channels.push_back(channel);
        }
        auto& listeners = subscribers_[channel];
        bool present = std::any_of(listeners.begin(), listeners.end(),
                                   [&](const std::shared_ptr<Client>& listener) { return listener.get() == &client; });
        if (!present) {
            listeners.push_back(client.shared_from_this());
        }
        confirmations += confirmation("subscribe", channel, client);
    }
    return confirmations;
}

Reply PubSub::unsubscribe(Client& client, const Args& args) {
    // With no channels named, it means every channel we're in.
    std::vector<std::string> channels =
        args.size() > 1 ? std::vector<std::string>(args.begin() + 1, args.end()) : client.channels;
    if (channels.empty()) {
        return resp::array({resp::bulk("unsubscribe"), resp::NULL_BULK, resp::integer(0)});
    }
    std::string confirmations;
    for (const std::string& channel : channels) {
        leave(client, channel);
        confirmations += confirmation("unsubscribe", channel, client);
    }
    return confirmations;
}

Reply PubSub::publish(const Args& args) {
    const std::string& channel = arg(args, 1);
    auto it = subscribers_.find(channel);
    std::string message = resp::bulkArray({"message", channel, arg(args, 2)});
    if (it == subscribers_.end()) {
        return resp::integer(0);
    }
    for (const std::shared_ptr<Client>& listener : it->second) {
        listener->send(message);
    }
    return resp::integer(static_cast<std::int64_t>(it->second.size()));
}

void PubSub::unsubscribeAll(Client& client) {
    std::vector<std::string> channels = client.channels;
    for (const std::string& channel : channels) {
        leave(client, channel);
    }
}

void PubSub::leave(Client& client, const std::string& channel) {
    auto mine = std::find(client.channels.begin(), client.channels.end(), channel);
    if (mine != client.channels.end()) {
        client.channels.erase(mine);
    }
    auto it = subscribers_.find(channel);
    if (it != subscribers_.end()) {
        auto& listeners = it->second;
        std::erase_if(listeners, [&](const std::shared_ptr<Client>& listener) { return listener.get() == &client; });
        if (listeners.empty()) {
            subscribers_.erase(it);
        }
    }
}
