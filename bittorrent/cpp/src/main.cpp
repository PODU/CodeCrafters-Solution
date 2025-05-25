#include <cstdio>
#include <cstdlib>
#include <iostream>
#include <stdexcept>
#include <string>
#include <vector>

#include "bencode.hpp"
#include "downloader.hpp"
#include "magnet.hpp"
#include "peer_connection.hpp"
#include "torrent.hpp"
#include "tracker.hpp"

namespace {

// Magnet links don't tell us the file size, but trackers want a "left" value, and any non-zero one does.
constexpr int64_t kUnknownLength = 999;

// Byte strings are printed as UTF-8 text. Bytes that aren't valid UTF-8 become U+FFFD, as Java's decoder does.
std::string sanitize_utf8(const std::string& bytes) {
    static const std::string replacement = "\xEF\xBF\xBD";
    std::string text;
    std::size_t i = 0;
    while (i < bytes.size()) {
        auto c = static_cast<unsigned char>(bytes[i]);
        std::size_t length = c < 0x80 ? 1 : (c >= 0xC2 && c <= 0xDF) ? 2 : (c >= 0xE0 && c <= 0xEF) ? 3
                           : (c >= 0xF0 && c <= 0xF4) ? 4 : 0;
        bool ok = length > 0 && i + length <= bytes.size();
        for (std::size_t k = 1; ok && k < length; k++) {
            auto next = static_cast<unsigned char>(bytes[i + k]);
            ok = (next & 0xC0) == 0x80;
            if (k == 1) {  // rule out overlong forms, surrogates and code points past U+10FFFF
                if (c == 0xE0) ok = ok && next >= 0xA0;
                if (c == 0xED) ok = ok && next <= 0x9F;
                if (c == 0xF0) ok = ok && next >= 0x90;
                if (c == 0xF4) ok = ok && next <= 0x8F;
            }
        }
        if (ok) {
            text.append(bytes, i, length);
            i += length;
        } else {
            text += replacement;
            i++;
        }
    }
    return text;
}

// A JSON string, escaped the way Gson does it with HTML escaping turned off.
std::string json_string(const std::string& bytes) {
    std::string text = sanitize_utf8(bytes);
    std::string out = "\"";
    for (std::size_t i = 0; i < text.size(); i++) {
        auto c = static_cast<unsigned char>(text[i]);
        switch (c) {
            case '"': out += "\\\""; break;
            case '\\': out += "\\\\"; break;
            case '\t': out += "\\t"; break;
            case '\b': out += "\\b"; break;
            case '\n': out += "\\n"; break;
            case '\r': out += "\\r"; break;
            case '\f': out += "\\f"; break;
            default:
                if (c < 0x20) {
                    char escape[8];
                    std::snprintf(escape, sizeof(escape), "\\u%04x", c);
                    out += escape;
                } else if (c == 0xE2 && i + 2 < text.size() && static_cast<unsigned char>(text[i + 1]) == 0x80 &&
                           (static_cast<unsigned char>(text[i + 2]) == 0xA8 ||
                            static_cast<unsigned char>(text[i + 2]) == 0xA9)) {
                    // Gson escapes the line and paragraph separators U+2028 and U+2029.
                    out += static_cast<unsigned char>(text[i + 2]) == 0xA8 ? "\\u2028" : "\\u2029";
                    i += 2;
                } else {
                    out += static_cast<char>(c);
                }
        }
    }
    return out + "\"";
}

std::string to_json(const Value& value) {
    if (value.is_string()) {
        return json_string(value.as_string());
    }
    if (value.is_integer()) {
        return std::to_string(value.as_integer());
    }
    std::string out;
    if (value.is_list()) {
        out = "[";
        for (const Value& item : value.as_list()) {
            if (out.size() > 1) out += ",";
            out += to_json(item);
        }
        return out + "]";
    }
    out = "{";
    for (const auto& [key, item] : value.as_dict()) {
        if (out.size() > 1) out += ",";
        out += json_string(key) + ":" + to_json(item);
    }
    return out + "}";
}

int parse_int(const std::string& text) {
    std::size_t end = 0;
    int value = 0;
    try {
        value = std::stoi(text, &end);
    } catch (const std::exception&) {
        end = 0;
    }
    if (end != text.size() || text.empty()) {
        throw std::invalid_argument("For input string: \"" + text + "\"");
    }
    return value;
}

Endpoint parse_peer(const std::string& text) {
    std::size_t colon = text.rfind(':');
    if (colon == std::string::npos) {
        throw std::invalid_argument("peer should look like <ip>:<port>, got " + text);
    }
    return {text.substr(0, colon), static_cast<uint16_t>(parse_int(text.substr(colon + 1)))};
}

// Java printed a missing tracker as "null", so we do too.
std::string tracker_of(const Magnet& magnet) {
    return magnet.tracker_url.value_or("null");
}

Downloader downloader_for(const Torrent& torrent, bool with_extensions) {
    return Downloader(torrent, tracker::peers(torrent.tracker_url, torrent.info_hash, torrent.length), with_extensions);
}

void magnet_handshake(const Magnet& magnet) {
    for (const Endpoint& peer : tracker::peers(tracker_of(magnet), magnet.info_hash, kUnknownLength)) {
        try {
            PeerConnection connection = PeerConnection::open(peer, magnet.info_hash, true);
            connection.exchange_extension_handshakes();
            std::cout << "Peer ID: " << to_hex(connection.remote_peer_id()) << "\n";
            if (auto id = connection.remote_metadata_extension_id()) {
                std::cout << "Peer Metadata Extension ID: " << *id << "\n";
            }
            return;
        } catch (const std::exception& e) {
            std::cerr << "Skipping peer " << peer.describe() << ": " << e.what() << "\n";
        }
    }
    throw std::runtime_error("couldn't complete a handshake with any peer");
}

// Turns a magnet link into a full torrent by asking peers for the info dictionary, one peer at a time.
Torrent magnet_torrent(const Magnet& magnet) {
    for (const Endpoint& peer : tracker::peers(tracker_of(magnet), magnet.info_hash, kUnknownLength)) {
        try {
            PeerConnection connection = PeerConnection::open(peer, magnet.info_hash, true);
            connection.exchange_extension_handshakes();
            return Torrent::from_info(tracker_of(magnet), connection.fetch_metadata(magnet.info_hash), magnet.info_hash);
        } catch (const std::exception& e) {
            std::cerr << "Skipping peer " << peer.describe() << ": " << e.what() << "\n";
        }
    }
    throw std::runtime_error("no peer would give us the torrent's metadata");
}

void run(const std::vector<std::string>& args) {
    // Commands that take -o <output> have their other arguments after it, as in the Java version.
    auto arg = [&](std::size_t i) -> const std::string& {
        if (i >= args.size()) throw std::invalid_argument("missing argument for " + args[0]);
        return args[i];
    };
    const std::string& command = args[0];

    if (command == "decode") {
        std::cout << to_json(bencode::decode(arg(1))) << "\n";
    } else if (command == "info") {
        std::cout << Torrent::from_file(arg(1)).describe() << "\n";
    } else if (command == "peers") {
        Torrent torrent = Torrent::from_file(arg(1));
        for (const Endpoint& peer : tracker::peers(torrent.tracker_url, torrent.info_hash, torrent.length)) {
            std::cout << peer.describe() << "\n";
        }
    } else if (command == "handshake") {
        Torrent torrent = Torrent::from_file(arg(1));
        PeerConnection connection = PeerConnection::open(parse_peer(arg(2)), torrent.info_hash, false);
        std::cout << "Peer ID: " << to_hex(connection.remote_peer_id()) << "\n";
    } else if (command == "download_piece") {
        Torrent torrent = Torrent::from_file(arg(3));
        downloader_for(torrent, false).download_piece(parse_int(arg(4)), arg(2));
    } else if (command == "download") {
        Torrent torrent = Torrent::from_file(arg(3));
        downloader_for(torrent, false).download_all(arg(2));
    } else if (command == "magnet_parse") {
        Magnet magnet = Magnet::parse(arg(1));
        std::cout << "Tracker URL: " << tracker_of(magnet) << "\n";
        std::cout << "Info Hash: " << to_hex(magnet.info_hash) << "\n";
    } else if (command == "magnet_handshake") {
        magnet_handshake(Magnet::parse(arg(1)));
    } else if (command == "magnet_info") {
        std::cout << magnet_torrent(Magnet::parse(arg(1))).describe() << "\n";
    } else if (command == "magnet_download_piece") {
        Torrent torrent = magnet_torrent(Magnet::parse(arg(3)));
        downloader_for(torrent, true).download_piece(parse_int(arg(4)), arg(2));
    } else if (command == "magnet_download") {
        Torrent torrent = magnet_torrent(Magnet::parse(arg(3)));
        downloader_for(torrent, true).download_all(arg(2));
    } else {
        std::cerr << "Unknown command: " << command << "\n";
        std::exit(1);
    }
}

}  // namespace

int main(int argc, char* argv[]) {
    // std::exit() in run() skips the normal flush.
    std::cout << std::unitbuf;
    std::cerr << std::unitbuf;

    if (argc < 3) {
        std::cerr << "Usage: ./your_program.sh <command> [args...]\n";
        return 1;
    }

    try {
        run(std::vector<std::string>(argv + 1, argv + argc));
    } catch (const std::exception& e) {
        std::cerr << "Error: " << e.what() << "\n";
        return 1;
    }
    return 0;
}
