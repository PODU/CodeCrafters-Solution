#pragma once

#include <functional>
#include <memory>

#include "common.hpp"

class Config;

/**
 * The append-only file: every write, in the same format clients send it, so it
 * can be replayed after a restart. A manifest next to it says which file is the
 * one currently being written to.
 */
class Aof {
public:
    /// Sets up the directory, manifest and file if they're missing, and replays whatever is already there.
    static std::unique_ptr<Aof> open(const Config& config, const std::function<void(const Args&)>& replay);

    ~Aof();
    Aof(const Aof&) = delete;
    Aof& operator=(const Aof&) = delete;

    void append(const Args& command);

private:
    Aof(int fd, bool syncEveryWrite);

    int fd_;
    bool syncEveryWrite_;
};
