#pragma once

#include <string>

#include "common.hpp"

class Config;
class Database;
class Replication;

/// Commands about the server itself rather than any data: PING, ECHO, CONFIG, INFO, COMMAND.
class ServerCommands {
public:
    ServerCommands(const Config& config, Replication& replication);
    void registerInto(HandlerMap& handlers);

private:
    Reply ping(Client& client, const Args& args);
    Reply config(const Args& args);

    const Config& config_;
    Replication& replication_;
};

/// Plain string keys, plus the commands that work on any key.
class StringCommands {
public:
    explicit StringCommands(Database& db);
    void registerInto(HandlerMap& handlers);

private:
    Reply set(const Args& args);
    Reply del(const Args& args);
    Reply incr(const Args& args);
    Reply keys(const Args& args);

    Database& db_;
};

/**
 * Bitmaps aren't a type of their own. They're ordinary strings read and written
 * one bit at a time, and bit 0 is the highest bit of the first byte.
 */
class BitmapCommands {
public:
    explicit BitmapCommands(Database& db);
    void registerInto(HandlerMap& handlers);

private:
    Reply setBit(const Args& args);
    Reply getBit(const Args& args);
    Reply bitCount(const Args& args);
    Reply bitOp(const Args& args);
    std::string bytesOf(const std::string& key);

    Database& db_;
};
