#define _POSIX_C_SOURCE 200809L

#include "net.h"

#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <poll.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>

#include "util.h"

/** Starts a non-blocking connect and waits for it, so a dead address can't hang us for minutes. */
static bool connect_with_timeout(int fd, const struct sockaddr *address, socklen_t length, int timeout_ms) {
    int flags = fcntl(fd, F_GETFL, 0);
    if (flags < 0 || fcntl(fd, F_SETFL, flags | O_NONBLOCK) < 0) {
        return false;
    }
    if (connect(fd, address, length) < 0) {
        if (errno != EINPROGRESS) {
            return false;
        }
        struct pollfd waiting = { .fd = fd, .events = POLLOUT };
        int ready;
        do {
            ready = poll(&waiting, 1, timeout_ms);
        } while (ready < 0 && errno == EINTR);
        if (ready == 0) {
            errno = ETIMEDOUT;
            return false;
        }
        if (ready < 0) {
            return false;
        }
        int error = 0;
        socklen_t error_length = sizeof error;
        if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &error_length) < 0) {
            return false;
        }
        if (error != 0) {
            errno = error;
            return false;
        }
    }
    return fcntl(fd, F_SETFL, flags) == 0;
}

int net_connect(const char *host, int port, int connect_timeout_ms, int read_timeout_ms) {
    char service[16];
    snprintf(service, sizeof service, "%d", port);
    struct addrinfo hints = { 0 };
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    struct addrinfo *addresses = NULL;
    int status = getaddrinfo(host, service, &hints, &addresses);
    if (status != 0) {
        set_error("can't resolve %s: %s", host, gai_strerror(status));
        return -1;
    }

    int saved_errno = ECONNREFUSED;
    for (struct addrinfo *address = addresses; address != NULL; address = address->ai_next) {
        int fd = socket(address->ai_family, address->ai_socktype, address->ai_protocol);
        if (fd < 0) {
            saved_errno = errno;
            continue;
        }
        if (connect_with_timeout(fd, address->ai_addr, address->ai_addrlen, connect_timeout_ms)) {
            struct timeval timeout = { .tv_sec = read_timeout_ms / 1000, .tv_usec = (read_timeout_ms % 1000) * 1000 };
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof timeout);
            setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof timeout);
            freeaddrinfo(addresses);
            return fd;
        }
        saved_errno = errno;
        close(fd);
    }
    freeaddrinfo(addresses);
    set_error("can't connect to %s:%d: %s", host, port, strerror(saved_errno));
    return -1;
}

bool net_send_all(int fd, const void *data, size_t length) {
    const unsigned char *bytes = data;
    while (length > 0) {
        ssize_t sent = send(fd, bytes, length, 0);
        if (sent < 0) {
            if (errno == EINTR) {
                continue;
            }
            set_error("send failed: %s", errno == EAGAIN || errno == EWOULDBLOCK ? "timed out" : strerror(errno));
            return false;
        }
        bytes += sent;
        length -= (size_t) sent;
    }
    return true;
}

ssize_t net_receive(int fd, void *data, size_t length) {
    while (true) {
        ssize_t received = recv(fd, data, length, 0);
        if (received >= 0) {
            return received;
        }
        if (errno == EINTR) {
            continue;
        }
        set_error("%s", errno == EAGAIN || errno == EWOULDBLOCK ? "Read timed out" : strerror(errno));
        return -1;
    }
}

void net_close(int fd) {
    if (fd >= 0) {
        close(fd);
    }
}
