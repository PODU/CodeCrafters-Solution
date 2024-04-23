#include "client.hpp"

#include <sys/socket.h>
#include <sys/types.h>
#include <unistd.h>

#include <cerrno>

Client::Client(int fd, bool authenticated) : authenticated(authenticated), fd_(fd) {}

Client::~Client() {
    if (fd_ >= 0) {
        ::close(fd_);
    }
}

void Client::send(std::string_view bytes) {
    if (fd_ < 0) {
        return;
    }
    std::lock_guard<std::mutex> guard(sendMutex_);
    if (broken_) {
        return;
    }
    const char* data = bytes.data();
    std::size_t left = bytes.size();
    while (left > 0) {
        ssize_t n = ::send(fd_, data, left, MSG_NOSIGNAL);
        if (n < 0) {
            if (errno == EINTR) {
                continue;
            }
            // The reading side will notice the broken connection and clean up.
            broken_ = true;
            return;
        }
        data += n;
        left -= static_cast<std::size_t>(n);
    }
}
