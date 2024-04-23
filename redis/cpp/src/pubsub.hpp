#pragma once

#include <memory>
#include <string>
#include <unordered_map>
#include <vector>

#include "common.hpp"

/// SUBSCRIBE, UNSUBSCRIBE and PUBLISH.
class PubSub {
public:
    void registerInto(HandlerMap& handlers);

    /// Drops every subscription, for a client that's gone.
    void unsubscribeAll(Client& client);

private:
    Reply subscribe(Client& client, const Args& args);
    Reply unsubscribe(Client& client, const Args& args);
    Reply publish(const Args& args);
    void leave(Client& client, const std::string& channel);

    std::unordered_map<std::string, std::vector<std::shared_ptr<Client>>> subscribers_;
};
