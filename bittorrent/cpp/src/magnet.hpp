#pragma once

#include <optional>
#include <string>

// A magnet link: magnet:?xt=urn:btih:<hex info hash>&dn=<name>&tr=<tracker url>
struct Magnet {
    std::string info_hash;  // raw bytes
    std::optional<std::string> name;
    std::optional<std::string> tracker_url;

    static Magnet parse(const std::string& link);
};
