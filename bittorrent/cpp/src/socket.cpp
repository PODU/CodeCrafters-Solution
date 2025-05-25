#include "socket.hpp"

#include <cerrno>
#include <cstring>
#include <stdexcept>
#include <utility>

#ifdef _WIN32
#include <winsock2.h>
#include <ws2tcpip.h>
#else
#include <fcntl.h>
#include <netdb.h>
#include <poll.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>
#endif

namespace {

constexpr std::size_t kReadChunk = 64 * 1024;

#ifdef _WIN32
using NativeSocket = SOCKET;
constexpr int kSendFlags = 0;

struct WinsockInit {
    WinsockInit() {
        WSADATA data;
        WSAStartup(MAKEWORD(2, 2), &data);
    }
};

void ensure_started() { static WinsockInit init; }
int last_error() { return WSAGetLastError(); }
bool is_timeout(int error) { return error == WSAETIMEDOUT || error == WSAEWOULDBLOCK; }
bool is_interrupted(int error) { return error == WSAEINTR; }
std::string error_text(int error) { return "socket error " + std::to_string(error); }
void close_native(NativeSocket s) { closesocket(s); }
bool valid(NativeSocket s) { return s != INVALID_SOCKET; }

void set_blocking(NativeSocket s, bool blocking) {
    u_long mode = blocking ? 0 : 1;
    ioctlsocket(s, FIONBIO, &mode);
}

bool connect_in_progress(int error) { return error == WSAEWOULDBLOCK || error == WSAEINPROGRESS; }

// Waits until a non-blocking connect finishes. Returns 0 on success, or an error code.
int wait_for_connect(NativeSocket s, int timeout_ms) {
    fd_set writable, failed;
    FD_ZERO(&writable);
    FD_ZERO(&failed);
    FD_SET(s, &writable);
    FD_SET(s, &failed);
    timeval timeout{timeout_ms / 1000, (timeout_ms % 1000) * 1000};
    int ready = select(0, nullptr, &writable, &failed, &timeout);
    if (ready == 0) return WSAETIMEDOUT;
    if (ready < 0) return last_error();
    int error = 0;
    int length = sizeof(error);
    getsockopt(s, SOL_SOCKET, SO_ERROR, reinterpret_cast<char*>(&error), &length);
    return error;
}
#else
using NativeSocket = int;
#ifdef MSG_NOSIGNAL
constexpr int kSendFlags = MSG_NOSIGNAL;  // a closed peer should be an error, not a SIGPIPE
#else
constexpr int kSendFlags = 0;
#endif

void ensure_started() {}
int last_error() { return errno; }
bool is_timeout(int error) { return error == EAGAIN || error == EWOULDBLOCK || error == ETIMEDOUT; }
bool is_interrupted(int error) { return error == EINTR; }
std::string error_text(int error) { return std::strerror(error); }
void close_native(NativeSocket s) { ::close(s); }
bool valid(NativeSocket s) { return s >= 0; }

void set_blocking(NativeSocket s, bool blocking) {
    int flags = fcntl(s, F_GETFL, 0);
    fcntl(s, F_SETFL, blocking ? (flags & ~O_NONBLOCK) : (flags | O_NONBLOCK));
}

bool connect_in_progress(int error) { return error == EINPROGRESS; }

int wait_for_connect(NativeSocket s, int timeout_ms) {
    pollfd target{s, POLLOUT, 0};
    int ready;
    do {
        ready = poll(&target, 1, timeout_ms);
    } while (ready < 0 && errno == EINTR);
    if (ready == 0) return ETIMEDOUT;
    if (ready < 0) return errno;
    int error = 0;
    socklen_t length = sizeof(error);
    getsockopt(s, SOL_SOCKET, SO_ERROR, &error, &length);
    return error;
}
#endif

NativeSocket native(intptr_t fd) { return static_cast<NativeSocket>(fd); }

}  // namespace

TcpSocket TcpSocket::connect(const Endpoint& endpoint, int timeout_ms) {
    ensure_started();

    addrinfo hints{};
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    addrinfo* addresses = nullptr;
    std::string port = std::to_string(endpoint.port);
    int status = getaddrinfo(endpoint.host.c_str(), port.c_str(), &hints, &addresses);
    if (status != 0 || addresses == nullptr) {
        throw std::runtime_error("can't resolve " + endpoint.host);
    }

    std::string failure = "no addresses";
    for (addrinfo* address = addresses; address != nullptr; address = address->ai_next) {
        NativeSocket s = socket(address->ai_family, address->ai_socktype, address->ai_protocol);
        if (!valid(s)) {
            failure = error_text(last_error());
            continue;
        }
        set_blocking(s, false);
        int error = 0;
        if (::connect(s, address->ai_addr, static_cast<int>(address->ai_addrlen)) != 0) {
            error = last_error();
            if (connect_in_progress(error)) error = wait_for_connect(s, timeout_ms);
        }
        if (error == 0) {
            set_blocking(s, true);
            freeaddrinfo(addresses);
            return TcpSocket(static_cast<intptr_t>(s));
        }
        failure = is_timeout(error) ? std::string("connect timed out") : error_text(error);
        close_native(s);
    }
    freeaddrinfo(addresses);
    throw std::runtime_error("can't connect to " + endpoint.describe() + ": " + failure);
}

TcpSocket::TcpSocket(TcpSocket&& other) noexcept
    : fd_(std::exchange(other.fd_, -1)),
      buffer_(std::move(other.buffer_)),
      buffer_start_(std::exchange(other.buffer_start_, 0)) {}

TcpSocket& TcpSocket::operator=(TcpSocket&& other) noexcept {
    if (this != &other) {
        close();
        fd_ = std::exchange(other.fd_, -1);
        buffer_ = std::move(other.buffer_);
        buffer_start_ = std::exchange(other.buffer_start_, 0);
    }
    return *this;
}

TcpSocket::~TcpSocket() { close(); }

void TcpSocket::close() {
    if (fd_ != -1) {
        close_native(native(fd_));
        fd_ = -1;
    }
}

void TcpSocket::set_read_timeout(int timeout_ms) {
#ifdef _WIN32
    DWORD timeout = static_cast<DWORD>(timeout_ms);
    setsockopt(native(fd_), SOL_SOCKET, SO_RCVTIMEO, reinterpret_cast<const char*>(&timeout), sizeof(timeout));
#else
    timeval timeout{timeout_ms / 1000, (timeout_ms % 1000) * 1000};
    setsockopt(native(fd_), SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
#endif
}

void TcpSocket::write_all(const std::string& data) {
    std::size_t sent = 0;
    while (sent < data.size()) {
        auto n = ::send(native(fd_), data.data() + sent, static_cast<int>(data.size() - sent), kSendFlags);
        if (n < 0) {
            int error = last_error();
            if (is_interrupted(error)) continue;
            throw std::runtime_error("write failed: " + error_text(error));
        }
        sent += static_cast<std::size_t>(n);
    }
}

bool TcpSocket::fill() {
    if (buffer_start_ > 0) {
        buffer_.erase(buffer_.begin(), buffer_.begin() + static_cast<std::ptrdiff_t>(buffer_start_));
        buffer_start_ = 0;
    }
    std::size_t old_size = buffer_.size();
    buffer_.resize(old_size + kReadChunk);
    while (true) {
        auto n = ::recv(native(fd_), buffer_.data() + old_size, static_cast<int>(kReadChunk), 0);
        if (n < 0) {
            int error = last_error();
            if (is_interrupted(error)) continue;
            buffer_.resize(old_size);
            throw std::runtime_error(is_timeout(error) ? std::string("read timed out") : "read failed: " + error_text(error));
        }
        buffer_.resize(old_size + static_cast<std::size_t>(n));
        return n > 0;
    }
}

std::string TcpSocket::read_exact(std::size_t count) {
    while (buffer_.size() - buffer_start_ < count) {
        if (!fill()) {
            throw std::runtime_error("connection closed by the other side");
        }
    }
    std::string result(buffer_.data() + buffer_start_, count);
    buffer_start_ += count;
    return result;
}

std::string TcpSocket::read_to_end() {
    while (fill()) {
    }
    std::string result(buffer_.data() + buffer_start_, buffer_.size() - buffer_start_);
    buffer_start_ = buffer_.size();
    return result;
}
