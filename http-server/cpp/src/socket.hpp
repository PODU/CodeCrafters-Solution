#pragma once

#include <array>
#include <chrono>
#include <cstddef>
#include <optional>
#include <stdexcept>
#include <string>
#include <string_view>

/** The client went away, or went quiet for too long. Either way there's nobody left to answer. */
class SocketError : public std::runtime_error {
public:
    using std::runtime_error::runtime_error;
};

/**
 * A connected TCP socket that owns its descriptor. Reads are buffered, since the request parser mostly reads a byte at a time.
 */
class Socket {
public:
    explicit Socket(int fd);
    ~Socket();
    Socket(const Socket&) = delete;
    Socket& operator=(const Socket&) = delete;

    /** Reads that wait longer than this throw SocketError. */
    void set_read_timeout(std::chrono::seconds timeout);

    /** The next byte, or nullopt at the end of the stream. */
    std::optional<unsigned char> read_byte();

    /** Reads n bytes, or fewer if the stream ends first. */
    std::string read_bytes(std::size_t n);

    void write_all(std::string_view data);

private:
    /** Refills the buffer. Returns false at the end of the stream. */
    bool fill();

    int fd_;
    std::array<char, 8192> buffer_{};
    std::size_t start_ = 0;
    std::size_t end_ = 0;
};
