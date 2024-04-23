#include "resp_reader.hpp"

#include <sys/socket.h>
#include <sys/types.h>

#include <algorithm>
#include <cerrno>
#include <utility>

#include "util.hpp"

namespace {
constexpr std::size_t kChunk = 64 * 1024;
}

RespReader::RespReader(int fd) : fd_(fd) {}

RespReader::RespReader(std::string data) : fd_(-1), buffer_(std::move(data)) {}

bool RespReader::fill() {
    if (fd_ < 0) {
        return false;
    }
    // Drop what's been consumed now and then, so the buffer doesn't grow forever.
    if (pos_ == buffer_.size()) {
        buffer_.clear();
        pos_ = 0;
    } else if (pos_ > kChunk) {
        buffer_.erase(0, pos_);
        pos_ = 0;
    }
    char chunk[kChunk];
    while (true) {
        ssize_t n = ::recv(fd_, chunk, sizeof chunk, 0);
        if (n > 0) {
            buffer_.append(chunk, static_cast<std::size_t>(n));
            return true;
        }
        if (n < 0 && errno == EINTR) {
            continue;
        }
        return false;  // closed, or broken: either way there's nothing more
    }
}

int RespReader::read() {
    if (pos_ == buffer_.size() && !fill()) {
        return -1;
    }
    bytesRead_++;
    return static_cast<unsigned char>(buffer_[pos_++]);
}

std::string RespReader::readLine() {
    std::size_t scanned = 0;  // bytes after pos_ already searched for '\n'
    while (true) {
        std::size_t newline = buffer_.find('\n', pos_ + scanned);
        if (newline != std::string::npos) {
            std::string line = buffer_.substr(pos_, newline - pos_);
            bytesRead_ += static_cast<std::int64_t>(newline - pos_ + 1);
            pos_ = newline + 1;
            if (!line.empty() && line.back() == '\r') {
                line.pop_back();
            }
            return line;
        }
        scanned = buffer_.size() - pos_;
        if (!fill()) {
            throw EofError("connection closed mid-line");
        }
    }
}

std::string RespReader::readExactly(std::size_t length) {
    while (buffer_.size() - pos_ < length) {
        if (!fill()) {
            throw EofError("connection closed mid-value");
        }
    }
    std::string data = buffer_.substr(pos_, length);
    pos_ += length;
    bytesRead_ += static_cast<std::int64_t>(length);
    return data;
}

void RespReader::expect(char expected) {
    int b = read();
    if (b == -1) {
        throw EofError("connection closed mid-command");
    }
    if (b != static_cast<unsigned char>(expected)) {
        throw ProtocolError(std::string("protocol error: expected '") + expected + "' but got " + std::to_string(b));
    }
}

std::int32_t RespReader::parseLength(const std::string& line) {
    auto value = tryParseInt(line);
    if (!value || *value < 0) {
        throw ProtocolError("protocol error: bad length '" + line + "'");
    }
    return *value;
}

std::optional<Args> RespReader::readCommand() {
    int first = read();
    if (first == -1) {
        return std::nullopt;
    }
    if (first != '*') {
        // An "inline" command, which is what you get from typing into telnet or nc.
        std::string line(1, static_cast<char>(first));
        line += readLine();
        return splitWords(line);
    }

    std::int32_t count = parseLength(readLine());
    Args args;
    args.reserve(static_cast<std::size_t>(std::min<std::int32_t>(count, 1024)));
    for (std::int32_t i = 0; i < count; i++) {
        expect('$');
        std::int32_t length = parseLength(readLine());
        args.push_back(readExactly(static_cast<std::size_t>(length)));
        readExactly(2);  // the \r\n after the value
    }
    return args;
}

std::string RespReader::readSnapshot() {
    expect('$');
    std::int32_t length = parseLength(readLine());
    return readExactly(static_cast<std::size_t>(length));
}
