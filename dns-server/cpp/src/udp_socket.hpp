#pragma once

#include <cerrno>
#include <chrono>
#include <system_error>

#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>

[[noreturn]] inline void throw_errno(const char* what) {
    throw std::system_error(errno, std::generic_category(), what);
}

/** Owns a UDP socket descriptor. */
class UdpSocket {
public:
    explicit UdpSocket(int family) : fd_(::socket(family, SOCK_DGRAM, 0)) {
        if (fd_ < 0) {
            throw_errno("socket");
        }
    }

    ~UdpSocket() {
        ::close(fd_);
    }

    UdpSocket(const UdpSocket&) = delete;
    UdpSocket& operator=(const UdpSocket&) = delete;

    int fd() const {
        return fd_;
    }

    /** Receives that wait longer than this fail with EAGAIN. */
    void set_receive_timeout(std::chrono::milliseconds timeout) {
        auto millis = timeout.count();
        timeval tv{.tv_sec = static_cast<time_t>(millis / 1000),
                   .tv_usec = static_cast<suseconds_t>(millis % 1000 * 1000)};
        if (::setsockopt(fd_, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv) < 0) {
            throw_errno("setsockopt");
        }
    }

private:
    int fd_;
};
