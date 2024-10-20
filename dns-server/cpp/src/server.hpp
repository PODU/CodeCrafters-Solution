#pragma once

#include "forwarder.hpp"
#include "message.hpp"

#include <cstdint>
#include <optional>
#include <span>
#include <vector>

#include <netinet/in.h>

/** Listens for DNS queries over UDP and answers each one on its own thread. */
class Server {
public:
    /** Without a forwarder, the server answers everything itself. */
    explicit Server(std::optional<Forwarder> forwarder);

    /** Runs until something goes wrong with the socket, then throws std::system_error. */
    [[noreturn]] void serve(std::uint16_t port);

    /** Builds the reply to one request, or returns nullopt when it's too broken to reply to. */
    std::optional<std::vector<std::uint8_t>> answer(std::span<const std::uint8_t> request) const;

private:
    void respond(int socket, std::span<const std::uint8_t> request, const sockaddr_in& client) const;

    std::vector<Message::ResourceRecord> answers_for(const Message::Question& question,
                                                     bool recursion_desired) const;

    std::optional<Forwarder> forwarder_;
};
