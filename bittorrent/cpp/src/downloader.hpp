#pragma once

#include <cstdint>
#include <string>
#include <vector>

#include "socket.hpp"
#include "torrent.hpp"

// Downloads pieces from several peers at once. Pieces sit in a shared queue
// and each peer gets its own thread that takes the next one. If a peer fails,
// its piece goes back in the queue for another peer, and that peer is dropped.
class Downloader {
public:
    Downloader(Torrent torrent, std::vector<Endpoint> peers, bool with_extensions)
        : torrent_(std::move(torrent)), peers_(std::move(peers)), with_extensions_(with_extensions) {}

    void download_piece(int index, const std::string& output);
    void download_all(const std::string& output);

private:
    // offset_override 0 puts everything at the start, for single-piece downloads.
    // -1 puts each piece at its real place in the file.
    void download(const std::vector<int>& pieces, const std::string& output, int64_t offset_override);

    Torrent torrent_;
    std::vector<Endpoint> peers_;
    bool with_extensions_;
};
