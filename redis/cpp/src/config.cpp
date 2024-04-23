#include "config.hpp"

#include <filesystem>
#include <stdexcept>

#include "util.hpp"

Config::Config() {
    values_["port"] = "6379";
    values_["dir"] = std::filesystem::absolute(std::filesystem::current_path()).string();
    values_["dbfilename"] = "dump.rdb";
    values_["appendonly"] = "no";
    values_["appenddirname"] = "appendonlydir";
    values_["appendfilename"] = "appendonly.aof";
    values_["appendfsync"] = "everysec";
}

Config Config::fromArgs(int argc, char** argv) {
    Config config;
    for (int i = 1; i + 1 < argc; i += 2) {
        std::string_view name = argv[i];
        if (name.starts_with("--")) {
            config.values_[toLower(name.substr(2))] = argv[i + 1];
        }
    }
    return config;
}

const std::string* Config::get(std::string_view name) const {
    auto it = values_.find(toLower(name));
    return it == values_.end() ? nullptr : &it->second;
}

int Config::port() const {
    auto port = tryParseInt(*get("port"));
    if (!port) {
        throw std::runtime_error("bad --port value: " + *get("port"));
    }
    return *port;
}

bool Config::appendOnly() const {
    return equalsIgnoreCase(*get("appendonly"), "yes");
}

const std::string* Config::replicaOf() const {
    return get("replicaof");
}
