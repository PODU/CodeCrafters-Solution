#include "downloader.hpp"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <deque>
#include <fstream>
#include <iostream>
#include <mutex>
#include <stdexcept>
#include <thread>

#include "peer_connection.hpp"

namespace {

constexpr std::size_t kMaxPeers = 5;

// The pieces still to fetch. Workers take from the front, and failed pieces go back on the front.
class PieceQueue {
public:
    explicit PieceQueue(const std::vector<int>& pieces) : pieces_(pieces.begin(), pieces.end()) {}

    // Waits up to timeout for a piece. Returns false if none turned up.
    bool poll(int& index, std::chrono::milliseconds timeout) {
        std::unique_lock lock(mutex_);
        if (!ready_.wait_for(lock, timeout, [&] { return !pieces_.empty(); })) {
            return false;
        }
        index = pieces_.front();
        pieces_.pop_front();
        return true;
    }

    void push_front(int index) {
        {
            std::lock_guard lock(mutex_);
            pieces_.push_front(index);
        }
        ready_.notify_one();
    }

private:
    std::mutex mutex_;
    std::condition_variable ready_;
    std::deque<int> pieces_;
};

// The output file, shared by the workers. Each write seeks to its own offset under a lock.
class OutputFile {
public:
    explicit OutputFile(const std::string& path) : file_(path, std::ios::binary | std::ios::out | std::ios::trunc) {
        if (!file_) {
            throw std::runtime_error("can't open " + path + " for writing");
        }
    }

    void write_at(int64_t offset, const std::string& data) {
        std::lock_guard lock(mutex_);
        file_.seekp(offset);
        file_.write(data.data(), static_cast<std::streamsize>(data.size()));
        file_.flush();
        if (!file_) {
            throw std::runtime_error("couldn't write to the output file");
        }
    }

private:
    std::mutex mutex_;
    std::ofstream file_;
};

}  // namespace

void Downloader::download_piece(int index, const std::string& output) {
    if (index < 0 || static_cast<std::size_t>(index) >= torrent_.piece_hashes.size()) {
        throw std::invalid_argument("there's no piece " + std::to_string(index) + ", the torrent has " +
                                    std::to_string(torrent_.piece_hashes.size()));
    }
    download({index}, output, 0);
}

void Downloader::download_all(const std::string& output) {
    std::vector<int> all;
    for (std::size_t i = 0; i < torrent_.piece_hashes.size(); i++) {
        all.push_back(static_cast<int>(i));
    }
    download(all, output, -1);
}

void Downloader::download(const std::vector<int>& pieces, const std::string& output, int64_t offset_override) {
    if (peers_.empty()) {
        throw std::runtime_error("the tracker didn't give us any peers");
    }

    PieceQueue queue(pieces);
    std::atomic<int> remaining(static_cast<int>(pieces.size()));
    OutputFile file(output);

    auto work = [&](const Endpoint& peer) {
        try {
            PeerConnection connection = PeerConnection::open(peer, torrent_.info_hash, with_extensions_);
            while (remaining.load() > 0) {
                // Poll rather than wait forever, so we notice when other workers have finished everything.
                int index;
                if (!queue.poll(index, std::chrono::milliseconds(200))) {
                    continue;
                }
                try {
                    std::string piece = connection.download_piece(index, torrent_.size_of_piece(index),
                                                                  torrent_.piece_hashes.at(static_cast<std::size_t>(index)));
                    int64_t offset = offset_override >= 0 ? offset_override : static_cast<int64_t>(index) * torrent_.piece_length;
                    file.write_at(offset, piece);
                    remaining--;
                } catch (...) {
                    queue.push_front(index);  // someone else can have a go
                    throw;
                }
            }
        } catch (const std::exception& e) {
            std::cerr << ("Giving up on peer " + peer.describe() + ": " + e.what() + "\n") << std::flush;
        }
    };

    std::vector<std::thread> workers;
    for (std::size_t i = 0; i < std::min(kMaxPeers, peers_.size()); i++) {
        workers.emplace_back(work, std::cref(peers_[i]));
    }
    for (std::thread& worker : workers) {
        worker.join();
    }

    if (remaining.load() > 0) {
        throw std::runtime_error("every peer failed with " + std::to_string(remaining.load()) +
                                 " piece(s) still missing");
    }
}
