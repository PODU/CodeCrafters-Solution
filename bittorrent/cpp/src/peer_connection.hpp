#pragma once

#include <cstdint>
#include <optional>
#include <string>

#include "bencode.hpp"
#include "socket.hpp"

// Our peer ID, picked once per run. Letters and digits only, so it can go into the tracker URL as-is.
const std::string& our_peer_id();

// One TCP connection to one peer, speaking the BitTorrent peer protocol (BEP 3) and the extension protocol (BEP 10).
class PeerConnection {
public:
    struct Message {
        int id;
        std::string payload;
    };

    // Connects and does the opening handshake. With extensions on, we also say we speak BEP 10.
    static PeerConnection open(const Endpoint& peer, const std::string& info_hash, bool with_extensions);

    const std::string& remote_peer_id() const { return remote_peer_id_; }

    // The peer's ID for ut_metadata, if it supports it.
    std::optional<int> remote_metadata_extension_id() const { return remote_metadata_extension_id_; }

    // Waits for the peer's bitfield, then trades extension handshakes if the
    // peer supports them. Afterwards we know which ID it wants for ut_metadata.
    void exchange_extension_handshakes();

    // Asks for the torrent's info dictionary over ut_metadata (BEP 9), and checks it against the info hash.
    Value fetch_metadata(const std::string& info_hash);

    // Downloads one piece in 16 KiB blocks, keeping a few requests in flight, and checks its hash.
    std::string download_piece(int index, int64_t size, const std::string& expected_hash);

private:
    explicit PeerConnection(TcpSocket socket) : socket_(std::move(socket)) {}

    void handshake(const std::string& info_hash, bool with_extensions);
    Message next_message();
    void remember_extension_ids(const std::string& payload);
    void send(int id, const std::string& payload);

    TcpSocket socket_;
    std::string remote_peer_id_;
    bool remote_supports_extensions_ = false;
    std::optional<int> remote_metadata_extension_id_;
    bool saw_bitfield_ = false;
    bool choked_ = true;
    bool sent_interested_ = false;
};
