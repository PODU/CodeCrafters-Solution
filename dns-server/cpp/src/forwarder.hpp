#pragma once

#include "message.hpp"

#include <cstdint>
#include <optional>
#include <string>
#include <vector>

#include <sys/socket.h>

/**
 * Passes questions on to another DNS server. That server only answers
 * messages with a single question in them, so each question goes on its own.
 */
class Forwarder {
public:
    /** Looks the host up once, here. If that fails, every resolve() throws. */
    Forwarder(const std::string& host, std::uint16_t port);

    /** The upstream server's answers to one question, or nullopt if it never replied. */
    std::optional<std::vector<Message::ResourceRecord>> resolve(const Message::Question& question,
                                                                bool recursion_desired) const;

private:
    std::string upstream_name_; // "host:port", for error messages
    std::optional<sockaddr_storage> upstream_;
    socklen_t upstream_length_ = 0;
};
