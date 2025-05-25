#pragma once

#include <cstddef>
#include <cstdint>
#include <string>
#include <vector>

struct Endpoint {
    std::string host;
    uint16_t port = 0;

    std::string describe() const { return host + ":" + std::to_string(port); }
};

// A connected TCP socket with a read buffer. Errors and timeouts throw std::runtime_error.
// Uses POSIX sockets, with a small Winsock fallback so it also builds on Windows.
class TcpSocket {
public:
    // Resolves host, then tries each address until one connects within the timeout.
    static TcpSocket connect(const Endpoint& endpoint, int timeout_ms);

    TcpSocket(TcpSocket&& other) noexcept;
    TcpSocket& operator=(TcpSocket&& other) noexcept;
    TcpSocket(const TcpSocket&) = delete;
    TcpSocket& operator=(const TcpSocket&) = delete;
    ~TcpSocket();

    // A read that waits longer than this fails, so a peer that goes quiet can't hang us.
    void set_read_timeout(int timeout_ms);

    void write_all(const std::string& data);

    // Reads exactly count bytes. TCP hands data over in whatever chunks it likes.
    std::string read_exact(std::size_t count);

    // Reads whatever is left until the other side closes the connection.
    std::string read_to_end();

private:
    explicit TcpSocket(intptr_t fd) : fd_(fd) {}
    void close();
    // Fills the buffer with at least one more byte. Returns false at end of stream.
    bool fill();

    intptr_t fd_ = -1;
    std::vector<char> buffer_;
    std::size_t buffer_start_ = 0;
};
