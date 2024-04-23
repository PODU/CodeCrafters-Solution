#pragma once

#include <cstddef>
#include <cstdint>
#include <optional>
#include <stdexcept>
#include <string>

#include "common.hpp"

/// The other side hung up partway through something.
struct EofError : std::runtime_error {
    using std::runtime_error::runtime_error;
};

/// Bytes that aren't valid RESP.
struct ProtocolError : std::runtime_error {
    using std::runtime_error::runtime_error;
};

/**
 * Reads commands off a socket (or out of a buffer, for the AOF), keeping count
 * of the bytes consumed for replication offsets. Whatever arrives beyond the
 * current command stays buffered for the next call, so commands split across
 * reads and several commands in one read both work.
 */
class RespReader {
public:
    /// Reads from a connected socket. The reader doesn't own the descriptor.
    explicit RespReader(int fd);

    /// Reads from data already in memory.
    explicit RespReader(std::string data);

    /// The next command, or nullopt once the other side hangs up between commands.
    /// Inline commands (a plain line of words) come back split on whitespace.
    std::optional<Args> readCommand();

    /// One line, without its line ending.
    std::string readLine();

    /// The snapshot a master sends after FULLRESYNC: like a bulk string, minus the trailing \r\n.
    std::string readSnapshot();

    std::int64_t bytesRead() const { return bytesRead_; }

private:
    /// Pulls more bytes in. False at end of input.
    bool fill();
    /// One byte, or -1 at end of input.
    int read();
    std::string readExactly(std::size_t length);
    void expect(char expected);
    static std::int32_t parseLength(const std::string& line);

    int fd_;
    std::string buffer_;
    std::size_t pos_ = 0;
    std::int64_t bytesRead_ = 0;
};
