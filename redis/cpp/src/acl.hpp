#pragma once

#include <string>
#include <unordered_map>
#include <vector>

#include "common.hpp"

/// Users, their passwords, and AUTH. Passwords are only ever kept as SHA-256 hashes.
class Acl {
public:
    Acl();
    void registerInto(HandlerMap& handlers);

    /// Whether a brand new connection starts out logged in.
    bool passwordlessLogin() const;

private:
    struct User {
        bool noPassword = false;
        std::vector<std::string> passwordHashes;
    };

    Reply acl(Client& client, const Args& args);
    Reply describe(const std::string& name) const;
    static void apply(User& user, const std::string& rule);
    Reply auth(Client& client, const Args& args);

    std::unordered_map<std::string, User> users_;
};
