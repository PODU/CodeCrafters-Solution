#pragma once

#include <cstdint>
#include <string>
#include <vector>

#include "socket.hpp"

// Asks an HTTP tracker which peers have the torrent.
namespace tracker {

std::vector<Endpoint> peers(const std::string& tracker_url, const std::string& info_hash, int64_t bytes_left);

}  // namespace tracker
