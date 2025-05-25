#include "torrent.hpp"

#include <algorithm>
#include <fstream>
#include <iterator>
#include <stdexcept>

#include "sha1.hpp"

namespace {

const Value& require(const Value& dict, const std::string& key) {
    const Value* value = dict.find(key);
    if (value == nullptr) {
        throw std::invalid_argument("torrent has no \"" + key + "\" field");
    }
    return *value;
}

}  // namespace

Torrent Torrent::from_file(const std::string& path) {
    std::ifstream file(path, std::ios::binary);
    if (!file) {
        throw std::runtime_error("can't read " + path);
    }
    std::string contents((std::istreambuf_iterator<char>(file)), std::istreambuf_iterator<char>());

    Value metainfo = bencode::decode(contents);
    const std::string& announce = require(metainfo, "announce").as_string();
    const Value& info = require(metainfo, "info");
    info.as_dict();  // throws if it isn't one
    // The info hash is the SHA-1 of the info dictionary exactly as bencoded.
    return from_info(announce, info, sha1(bencode::encode(info)));
}

Torrent Torrent::from_info(const std::string& tracker_url, const Value& info, const std::string& info_hash) {
    Torrent torrent;
    torrent.tracker_url = tracker_url;
    torrent.info_hash = info_hash;
    torrent.length = require(info, "length").as_integer();
    torrent.piece_length = require(info, "piece length").as_integer();
    const std::string& pieces = require(info, "pieces").as_string();
    for (std::size_t i = 0; i + 20 <= pieces.size(); i += 20) {
        torrent.piece_hashes.push_back(pieces.substr(i, 20));
    }
    return torrent;
}

int64_t Torrent::size_of_piece(int index) const {
    int64_t start = static_cast<int64_t>(index) * piece_length;
    return std::min(piece_length, length - start);
}

std::string Torrent::describe() const {
    std::string text = "Tracker URL: " + tracker_url + "\n" +
                       "Length: " + std::to_string(length) + "\n" +
                       "Info Hash: " + to_hex(info_hash) + "\n" +
                       "Piece Length: " + std::to_string(piece_length) + "\n" +
                       "Piece Hashes:";
    for (const std::string& hash : piece_hashes) {
        text += "\n" + to_hex(hash);
    }
    return text;
}

std::string to_hex(const std::string& bytes) {
    static const char digits[] = "0123456789abcdef";
    std::string hex;
    for (unsigned char byte : bytes) {
        hex += digits[byte >> 4];
        hex += digits[byte & 0x0F];
    }
    return hex;
}
