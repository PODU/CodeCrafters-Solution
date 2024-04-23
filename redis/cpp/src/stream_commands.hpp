#pragma once

#include <string>
#include <vector>

#include "common.hpp"
#include "database.hpp"

/// XADD, XRANGE and XREAD (including BLOCK).
class StreamCommands {
public:
    explicit StreamCommands(Database& db);
    void registerInto(HandlerMap& handlers);

private:
    Reply add(const Args& args);
    Reply range(const Args& args);
    Reply read(const Args& args);
    std::vector<std::string> newEntries(const std::vector<std::string>& keys, const std::vector<StreamId>& after);

    Database& db_;
};
