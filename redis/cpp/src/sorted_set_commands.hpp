#pragma once

#include "common.hpp"

class Database;

/// ZADD, ZRANK, ZRANGE, ZCARD, ZSCORE, ZREM.
class SortedSetCommands {
public:
    explicit SortedSetCommands(Database& db);
    void registerInto(HandlerMap& handlers);

private:
    Reply add(const Args& args);
    Reply range(const Args& args);
    Reply remove(const Args& args);

    Database& db_;
};

/**
 * Locations live in an ordinary sorted set. Each score is a 52-bit geohash made
 * by interleaving the bits of the latitude and longitude, so places that are
 * close together tend to get scores that are close together.
 */
class GeoCommands {
public:
    explicit GeoCommands(Database& db);
    void registerInto(HandlerMap& handlers);

private:
    Reply add(const Args& args);
    Reply position(const Args& args);
    Reply distance(const Args& args);
    Reply search(const Args& args);

    Database& db_;
};
