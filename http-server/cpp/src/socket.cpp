#include "socket.hpp"

#include <algorithm>
#include <cerrno>
#include <system_error>

#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>

namespace {

SocketError socket_error() {
    return SocketError(std::generic_category().message(errno));
}

} // namespace

Socket::Socket(int fd) : fd_(fd) {}

Socket::~Socket() {
    ::close(fd_);
}

void Socket::set_read_timeout(std::chrono::seconds timeout) {
    timeval tv{.tv_sec = static_cast<time_t>(timeout.count()), .tv_usec = 0};
    if (::setsockopt(fd_, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv) < 0) {
        throw socket_error();
    }
}

std::optional<unsigned char> Socket::read_byte() {
    if (start_ == end_ && !fill()) {
        return std::nullopt;
    }
    return static_cast<unsigned char>(buffer_[start_++]);
}

std::string Socket::read_bytes(std::size_t n) {
    std::string out;
    out.reserve(n);
    while (out.size() < n) {
        if (start_ == end_ && !fill()) {
            break;
        }
        std::size_t take = std::min(n - out.size(), end_ - start_);
        out.append(buffer_.data() + start_, take);
        start_ += take;
    }
    return out;
}

void Socket::write_all(std::string_view data) {
    while (!data.empty()) {
        // MSG_NOSIGNAL: a client that hung up should cost us an error code, not
        // a SIGPIPE that kills the whole process.
        ssize_t sent = ::send(fd_, data.data(), data.size(), MSG_NOSIGNAL);
        if (sent < 0) {
            if (errno == EINTR) {
                continue;
            }
            throw socket_error();
        }
        data.remove_prefix(static_cast<std::size_t>(sent));
    }
}

bool Socket::fill() {
    while (true) {
        ssize_t received = ::recv(fd_, buffer_.data(), buffer_.size(), 0);
        if (received > 0) {
            start_ = 0;
            end_ = static_cast<std::size_t>(received);
            return true;
        }
        if (received == 0) {
            return false;
        }
        if (errno == EINTR) {
            continue;
        }
        if (errno == EAGAIN || errno == EWOULDBLOCK) {
            throw SocketError("timed out waiting for the client"); // SO_RCVTIMEO expired
        }
        throw socket_error();
    }
}
