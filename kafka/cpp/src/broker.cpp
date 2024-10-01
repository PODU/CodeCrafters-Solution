#include "broker.hpp"

#include <arpa/inet.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <sys/socket.h>
#include <unistd.h>

#include <cerrno>
#include <cstring>
#include <iostream>
#include <system_error>
#include <thread>

namespace {

constexpr std::uint32_t MAX_REQUEST_SIZE = 64 * 1024 * 1024;

// Reads exactly `length` bytes. Returns false if the client hangs up first.
bool read_fully(int fd, std::uint8_t *buffer, std::size_t length) {
    std::size_t done = 0;
    while (done < length) {
        ssize_t n = recv(fd, buffer + done, length - done, 0);
        if (n == 0) return false;
        if (n < 0) {
            if (errno == EINTR) continue;
            throw std::system_error(errno, std::generic_category(), "recv");
        }
        done += static_cast<std::size_t>(n);
    }
    return true;
}

void write_fully(int fd, const std::uint8_t *buffer, std::size_t length) {
    std::size_t done = 0;
    while (done < length) {
        ssize_t n = send(fd, buffer + done, length - done, MSG_NOSIGNAL);
        if (n < 0) {
            if (errno == EINTR) continue;
            throw std::system_error(errno, std::generic_category(), "send");
        }
        done += static_cast<std::size_t>(n);
    }
}

Request parse_header(const Bytes &message) {
    WireReader reader(message);
    std::int16_t api_key = reader.int16();
    std::int16_t api_version = reader.int16();
    std::int32_t correlation_id = reader.int32();
    std::optional<std::string> client_id = reader.nullable_string();
    reader.skip_tagged_fields();
    return Request{api_key, api_version, correlation_id, std::move(client_id), reader};
}

[[noreturn]] void fail(const char *what) { throw std::system_error(errno, std::generic_category(), what); }

} // namespace

void Broker::run() {
    int server_fd = socket(AF_INET, SOCK_STREAM, 0);
    if (server_fd < 0) fail("socket");
    // The tester restarts us often, so don't trip over the old socket.
    int reuse = 1;
    if (setsockopt(server_fd, SOL_SOCKET, SO_REUSEADDR, &reuse, sizeof reuse) < 0) fail("setsockopt");
    sockaddr_in address{};
    address.sin_family = AF_INET;
    address.sin_port = htons(static_cast<std::uint16_t>(port_));
    address.sin_addr.s_addr = htonl(INADDR_ANY);
    if (bind(server_fd, reinterpret_cast<sockaddr *>(&address), sizeof address) != 0) fail("bind");
    if (listen(server_fd, 128) != 0) fail("listen");

    while (true) {
        int client_fd = accept(server_fd, nullptr, nullptr);
        if (client_fd < 0) {
            if (errno != EINTR) std::cerr << "accept: " << std::strerror(errno) << '\n';
            continue;
        }
        int no_delay = 1;
        setsockopt(client_fd, IPPROTO_TCP, TCP_NODELAY, &no_delay, sizeof no_delay);
        try {
            std::thread([this, client_fd] { serve(client_fd); }).detach();
        } catch (const std::system_error &e) {
            std::cerr << "Couldn't start a thread: " << e.what() << '\n';
            close(client_fd);
        }
    }
}

void Broker::serve(int fd) const {
    try {
        std::uint8_t size_bytes[4];
        // The loop ends when the client hangs up between requests, which is how connections normally end.
        while (read_fully(fd, size_bytes, sizeof size_bytes)) {
            std::uint32_t size = read_be32(size_bytes);
            if (size > MAX_REQUEST_SIZE) throw WireError("request of " + std::to_string(size) + " bytes");
            Bytes message(size);
            if (!read_fully(fd, message.data(), message.size())) break;

            Request request = parse_header(message);
            Bytes body = respond(request);
            WireWriter framed;
            framed.int32(static_cast<std::int32_t>(body.size())).bytes(body);
            write_fully(fd, framed.data().data(), framed.data().size());
        }
    } catch (const std::exception &e) {
        std::cerr << "Dropping a connection: " << e.what() << '\n';
    }
    close(fd);
}

// The response without its size prefix: the response header, then the body.
Bytes Broker::respond(Request &request) const {
    WireWriter response;
    response.int32(request.correlation_id);
    switch (request.api_key) {
    // ApiVersions always uses the old response header with no tagged fields, so
    // that even a client that doesn't know which versions we speak can read it.
    case API_VERSIONS:
        response.bytes(api_versions::respond(request));
        break;
    case API_DESCRIBE_TOPIC_PARTITIONS:
        response.empty_tagged_fields().bytes(
            describe_topic_partitions::respond(request, ClusterMetadata::load(log_directory_)));
        break;
    case API_FETCH:
        response.empty_tagged_fields().bytes(fetch::respond(request, ClusterMetadata::load(log_directory_), log_directory_));
        break;
    case API_PRODUCE:
        response.empty_tagged_fields().bytes(
            produce::respond(request, ClusterMetadata::load(log_directory_), log_directory_));
        break;
    default:
        throw WireError("unsupported API key " + std::to_string(request.api_key));
    }
    return response.take();
}
