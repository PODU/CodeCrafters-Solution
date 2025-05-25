#include "peer_connection.hpp"

#include <algorithm>
#include <random>
#include <stdexcept>

#include "sha1.hpp"

namespace {

const std::string kProtocol = "BitTorrent protocol";
constexpr int64_t kBlockSize = 16 * 1024;
constexpr int kMaxPendingRequests = 5;
constexpr int kConnectTimeoutMs = 10'000;
constexpr int kReadTimeoutMs = 30'000;  // a peer that goes quiet this long isn't coming back

// Nothing legitimate comes close to this. It stops a garbage length prefix from allocating gigabytes.
constexpr uint32_t kMaxMessageLength = 4 * 1024 * 1024;

// The ID we ask peers to use when they send us ut_metadata messages. Any value from 1 to 255 works.
constexpr int kOurMetadataExtensionId = 16;

// Message IDs from the spec.
constexpr int kChoke = 0;
constexpr int kUnchoke = 1;
constexpr int kInterested = 2;
constexpr int kBitfield = 5;
constexpr int kRequest = 6;
constexpr int kPiece = 7;
constexpr int kExtended = 20;

std::string big_endian(uint32_t value) {
    return {static_cast<char>(value >> 24), static_cast<char>(value >> 16), static_cast<char>(value >> 8),
            static_cast<char>(value)};
}

uint32_t read_big_endian(const std::string& bytes, std::size_t at) {
    auto byte = [&](std::size_t i) { return static_cast<uint32_t>(static_cast<unsigned char>(bytes[at + i])); };
    return (byte(0) << 24) | (byte(1) << 16) | (byte(2) << 8) | byte(3);
}

std::string random_peer_id() {
    const std::string alphabet = "abcdefghijklmnopqrstuvwxyz0123456789";
    std::random_device random;
    std::uniform_int_distribution<std::size_t> pick(0, alphabet.size() - 1);
    std::string id = "-JT0001-";  // a client tag, as the common peer ID convention suggests
    while (id.size() < 20) {
        id += alphabet[pick(random)];
    }
    return id;
}

}  // namespace

const std::string& our_peer_id() {
    static const std::string id = random_peer_id();
    return id;
}

PeerConnection PeerConnection::open(const Endpoint& peer, const std::string& info_hash, bool with_extensions) {
    TcpSocket socket = TcpSocket::connect(peer, kConnectTimeoutMs);
    socket.set_read_timeout(kReadTimeoutMs);
    PeerConnection connection(std::move(socket));
    connection.handshake(info_hash, with_extensions);
    return connection;
}

void PeerConnection::handshake(const std::string& info_hash, bool with_extensions) {
    std::string reserved(8, '\0');
    if (with_extensions) {
        reserved[5] = 0x10;  // bit 20 from the right says "I support the extension protocol"
    }
    socket_.write_all(static_cast<char>(kProtocol.size()) + kProtocol + reserved + info_hash + our_peer_id());

    std::size_t protocol_length = static_cast<unsigned char>(socket_.read_exact(1)[0]);
    std::string protocol = socket_.read_exact(protocol_length);
    std::string their_reserved = socket_.read_exact(8);
    std::string their_info_hash = socket_.read_exact(20);
    remote_peer_id_ = socket_.read_exact(20);
    if (protocol != kProtocol) {
        throw std::runtime_error("peer didn't answer with a BitTorrent handshake");
    }
    if (their_info_hash != info_hash) {
        throw std::runtime_error("peer is serving a different torrent");
    }
    remote_supports_extensions_ = (their_reserved[5] & 0x10) != 0;
}

void PeerConnection::exchange_extension_handshakes() {
    while (!saw_bitfield_) {
        next_message();
    }
    if (!remote_supports_extensions_) {
        return;
    }
    Value dictionary(Dict{{"m", Value(Dict{{"ut_metadata", Value(int64_t{kOurMetadataExtensionId})}})}});
    send(kExtended, std::string(1, '\0') + bencode::encode(dictionary));
    while (!remote_metadata_extension_id_) {
        next_message();
    }
}

Value PeerConnection::fetch_metadata(const std::string& info_hash) {
    if (!remote_metadata_extension_id_) {
        throw std::runtime_error("peer doesn't support the metadata extension");
    }
    Value request(Dict{{"msg_type", Value(int64_t{0})}, {"piece", Value(int64_t{0})}});
    send(kExtended, std::string(1, static_cast<char>(*remote_metadata_extension_id_)) + bencode::encode(request));

    while (true) {
        Message message = next_message();
        if (message.id != kExtended || message.payload.empty() ||
            static_cast<unsigned char>(message.payload[0]) != kOurMetadataExtensionId) {
            continue;
        }
        // The payload is a bencoded header, and the metadata itself follows straight after it.
        std::string body = message.payload.substr(1);
        std::size_t header_end = 0;
        Value header = bencode::decode_prefix(body, header_end);
        const Value* type = header.find("msg_type");
        if (type == nullptr || type->as_integer() != 1) {
            throw std::runtime_error("peer rejected our metadata request");
        }
        std::string metadata = body.substr(header_end);
        if (sha1(metadata) != info_hash) {
            throw std::runtime_error("metadata from peer doesn't match the info hash");
        }
        Value info = bencode::decode(metadata);
        info.as_dict();  // throws if it isn't a dictionary
        return info;
    }
}

std::string PeerConnection::download_piece(int index, int64_t size, const std::string& expected_hash) {
    if (!sent_interested_) {
        send(kInterested, "");
        sent_interested_ = true;
    }
    while (choked_) {
        next_message();
    }

    std::string piece(static_cast<std::size_t>(size), '\0');
    int64_t block_count = (size + kBlockSize - 1) / kBlockSize;
    int64_t requested = 0;
    int64_t received = 0;
    while (received < block_count) {
        // Asking for one block at a time means a round trip per block. A few at once keeps the pipe full.
        while (requested < block_count && requested - received < kMaxPendingRequests) {
            int64_t begin = requested * kBlockSize;
            send(kRequest, big_endian(static_cast<uint32_t>(index)) + big_endian(static_cast<uint32_t>(begin)) +
                               big_endian(static_cast<uint32_t>(std::min(kBlockSize, size - begin))));
            requested++;
        }

        Message message = next_message();
        if (message.id == kChoke) {
            throw std::runtime_error("peer choked us mid-piece");
        }
        if (message.id != kPiece) {
            continue;
        }
        if (message.payload.size() < 8) {
            throw std::runtime_error("peer sent a truncated piece message");
        }
        uint32_t piece_index = read_big_endian(message.payload, 0);
        uint32_t begin = read_big_endian(message.payload, 4);
        if (piece_index == static_cast<uint32_t>(index)) {
            std::size_t block_length = message.payload.size() - 8;
            if (begin > piece.size() || block_length > piece.size() - begin) {
                throw std::runtime_error("peer sent a block outside the piece");
            }
            std::copy(message.payload.begin() + 8, message.payload.end(), piece.begin() + begin);
            received++;
        }
    }

    if (sha1(piece) != expected_hash) {
        throw std::runtime_error("piece " + std::to_string(index) + " failed its hash check");
    }
    return piece;
}

PeerConnection::Message PeerConnection::next_message() {
    while (true) {
        uint32_t length = read_big_endian(socket_.read_exact(4), 0);
        if (length == 0) {
            continue;  // keep-alive
        }
        if (length > kMaxMessageLength) {
            throw std::runtime_error("peer sent a message of " + std::to_string(length) + " bytes");
        }
        int id = static_cast<unsigned char>(socket_.read_exact(1)[0]);
        std::string payload = socket_.read_exact(length - 1);

        switch (id) {
            case kChoke: choked_ = true; break;
            case kUnchoke: choked_ = false; break;
            case kBitfield: saw_bitfield_ = true; break;
            case kExtended:
                if (!payload.empty() && payload[0] == 0) {
                    remember_extension_ids(payload);
                }
                break;
            default: break;
        }
        return {id, std::move(payload)};
    }
}

void PeerConnection::remember_extension_ids(const std::string& payload) {
    Value handshake = bencode::decode(payload.substr(1));
    const Value* extensions = handshake.find("m");
    if (extensions == nullptr || !extensions->is_dict()) {
        return;
    }
    const Value* id = extensions->find("ut_metadata");
    if (id != nullptr && id->is_integer()) {
        remote_metadata_extension_id_ = static_cast<int>(id->as_integer());
    }
}

void PeerConnection::send(int id, const std::string& payload) {
    socket_.write_all(big_endian(static_cast<uint32_t>(payload.size() + 1)) + static_cast<char>(id) + payload);
}
