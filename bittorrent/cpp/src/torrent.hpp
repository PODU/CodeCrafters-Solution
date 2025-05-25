#pragma once

#include <cstdint>
#include <string>
#include <vector>

#include "bencode.hpp"

// What we need to know about a single-file torrent, whether it came from a .torrent file or a magnet link.
// Hashes are kept as raw 20-byte strings.
struct Torrent {
    std::string tracker_url;
    std::string info_hash;
    int64_t length = 0;
    int64_t piece_length = 0;
    std::vector<std::string> piece_hashes;

    static Torrent from_file(const std::string& path);

    // For magnet links, where the info dictionary arrives from a peer instead of a file.
    static Torrent from_info(const std::string& tracker_url, const Value& info, const std::string& info_hash);

    // Every piece is piece_length long except the last, which gets whatever is left over.
    int64_t size_of_piece(int index) const;

    std::string describe() const;
};

std::string to_hex(const std::string& bytes);
