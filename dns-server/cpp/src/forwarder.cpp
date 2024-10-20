#include "forwarder.hpp"

#include "udp_socket.hpp"

#include <algorithm>
#include <array>
#include <cerrno>
#include <chrono>
#include <cstring>
#include <random>
#include <stdexcept>
#include <utility>

#include <netdb.h>

namespace {

// Clients usually give up after about two seconds, so leave time to answer them anyway.
constexpr std::chrono::milliseconds timeout{1000};

std::uint16_t fresh_id() {
    thread_local std::mt19937 random{std::random_device{}()};
    return static_cast<std::uint16_t>(std::uniform_int_distribution<int>(0, 0xFFFF)(random));
}

} // namespace

Forwarder::Forwarder(const std::string& host, std::uint16_t port)
        : upstream_name_(host + ":" + std::to_string(port)) {
    // "[::1]" is how an IPv6 address is written next to a port; the lookup wants it bare.
    std::string bare = host;
    if (bare.size() >= 2 && bare.front() == '[' && bare.back() == ']') {
        bare = bare.substr(1, bare.size() - 2);
    }
    addrinfo hints{};
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_DGRAM;
    hints.ai_flags = AI_NUMERICSERV;
    addrinfo* found = nullptr;
    std::string service = std::to_string(port);
    // An empty host means this machine: getaddrinfo gives the loopback address for a null host.
    if (::getaddrinfo(bare.empty() ? nullptr : bare.c_str(), service.c_str(), &hints, &found) != 0) {
        return;
    }
    // Prefer an IPv4 address when the name has both.
    const addrinfo* chosen = found;
    for (const addrinfo* candidate = found; candidate != nullptr; candidate = candidate->ai_next) {
        if (candidate->ai_family == AF_INET) {
            chosen = candidate;
            break;
        }
    }
    upstream_.emplace();
    std::memcpy(&*upstream_, chosen->ai_addr, chosen->ai_addrlen);
    upstream_length_ = chosen->ai_addrlen;
    ::freeaddrinfo(found);
}

std::optional<std::vector<Message::ResourceRecord>> Forwarder::resolve(const Message::Question& question,
                                                                       bool recursion_desired) const {
    if (!upstream_) {
        throw std::runtime_error("couldn't look up " + upstream_name_);
    }
    // A fresh ID for each query, so a late reply to some earlier query can't be mistaken for this one.
    std::uint16_t id = fresh_id();
    Message query{.header = {.id = id, .recursion_desired = recursion_desired}, .questions = {question}};
    std::vector<std::uint8_t> bytes = query.to_bytes();

    // Each query gets its own socket, so replies can't get mixed up between threads.
    UdpSocket socket(upstream_->ss_family);
    if (::sendto(socket.fd(), bytes.data(), bytes.size(), 0, reinterpret_cast<const sockaddr*>(&*upstream_),
                 upstream_length_) < 0) {
        throw_errno("sendto");
    }
    std::array<std::uint8_t, 4096> buffer{};
    auto deadline = std::chrono::steady_clock::now() + timeout;
    while (true) {
        auto now = std::chrono::steady_clock::now();
        if (now >= deadline) {
            return std::nullopt;
        }
        // Stray packets don't get to stretch the wait past the deadline.
        auto remaining = std::chrono::duration_cast<std::chrono::milliseconds>(deadline - now);
        socket.set_receive_timeout(std::max(remaining, std::chrono::milliseconds{1}));
        ssize_t received = ::recv(socket.fd(), buffer.data(), buffer.size(), 0);
        if (received < 0) {
            if (errno == EAGAIN || errno == EWOULDBLOCK) {
                return std::nullopt;
            }
            if (errno == EINTR) {
                continue;
            }
            throw_errno("recv");
        }
        Message reply;
        try {
            reply = Message::parse(std::span(buffer.data(), static_cast<std::size_t>(received)));
        } catch (const MalformedMessage&) {
            continue;
        }
        if (reply.header.response && reply.header.id == id) {
            return std::move(reply.answers);
        }
    }
}
