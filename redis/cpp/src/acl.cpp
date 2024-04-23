#include "acl.hpp"

#include <algorithm>

#include "client.hpp"
#include "resp.hpp"
#include "sha256.hpp"
#include "util.hpp"

Acl::Acl() {
    // Out of the box the default user needs no password, so everyone gets in.
    users_["default"].noPassword = true;
}

bool Acl::passwordlessLogin() const {
    return users_.at("default").noPassword;
}

void Acl::registerInto(HandlerMap& handlers) {
    handlers["ACL"] = [this](Client& client, const Args& args) { return acl(client, args); };
    handlers["AUTH"] = [this](Client& client, const Args& args) { return auth(client, args); };
}

Reply Acl::acl(Client& client, const Args& args) {
    std::string subcommand = toUpper(arg(args, 1));
    if (subcommand == "WHOAMI") {
        return resp::bulk(client.username);
    }
    if (subcommand == "GETUSER") {
        return describe(arg(args, 2));
    }
    if (subcommand == "SETUSER") {
        User& user = users_[arg(args, 2)];
        for (std::size_t i = 3; i < args.size(); i++) {
            apply(user, args[i]);
        }
        return resp::OK;
    }
    throw CommandError("ERR unknown subcommand '" + args[1] + "'");
}

Reply Acl::describe(const std::string& name) const {
    auto it = users_.find(name);
    if (it == users_.end()) {
        return resp::NULL_BULK;
    }
    const User& user = it->second;
    std::vector<std::string> flags;
    if (user.noPassword) {
        flags.push_back("nopass");
    }
    return resp::array({resp::bulk("flags"), resp::bulkArray(flags), resp::bulk("passwords"),
                        resp::bulkArray(user.passwordHashes)});
}

void Acl::apply(User& user, const std::string& rule) {
    if (rule.starts_with('>')) {
        user.passwordHashes.push_back(sha256Hex(std::string_view(rule).substr(1)));
        user.noPassword = false;
    } else if (rule.starts_with('<')) {
        auto it = std::find(user.passwordHashes.begin(), user.passwordHashes.end(),
                            sha256Hex(std::string_view(rule).substr(1)));
        if (it != user.passwordHashes.end()) {
            user.passwordHashes.erase(it);
        }
    } else if (equalsIgnoreCase(rule, "nopass")) {
        user.noPassword = true;
        user.passwordHashes.clear();
    } else if (equalsIgnoreCase(rule, "resetpass")) {
        user.noPassword = false;
        user.passwordHashes.clear();
    } else if (!equalsIgnoreCase(rule, "on") && !equalsIgnoreCase(rule, "off")) {
        throw CommandError("ERR Error in ACL SETUSER modifier '" + rule + "': Syntax error");
    }
}

/// AUTH password, or AUTH username password.
Reply Acl::auth(Client& client, const Args& args) {
    if (args.size() < 2) {
        throw WrongArgCount();
    }
    std::string name = args.size() > 2 ? args[1] : std::string("default");
    const std::string& password = args.back();

    auto it = users_.find(name);
    bool accepted = false;
    if (it != users_.end()) {
        const User& user = it->second;
        if (user.noPassword) {
            accepted = true;
        } else {
            std::string hash = sha256Hex(password);
            accepted = std::find(user.passwordHashes.begin(), user.passwordHashes.end(), hash) !=
                       user.passwordHashes.end();
        }
    }
    if (!accepted) {
        return resp::error("WRONGPASS invalid username-password pair or user is disabled.");
    }
    client.authenticated = true;
    client.username = name;
    return resp::OK;
}
