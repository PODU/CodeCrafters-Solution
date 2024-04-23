#pragma once

#include <map>
#include <string>
#include <string_view>

/// Startup settings. Anything passed as --name value lands here and can be read back with CONFIG GET.
class Config {
public:
    static Config fromArgs(int argc, char** argv);

    /// Null for settings we've never heard of.
    const std::string* get(std::string_view name) const;

    int port() const;
    bool appendOnly() const;

    /// "host port" when we're a replica, otherwise null.
    const std::string* replicaOf() const;

private:
    Config();

    std::map<std::string, std::string> values_;
};
