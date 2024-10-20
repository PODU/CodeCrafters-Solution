#include "server.hpp"

#include "udp_socket.hpp"

#include <array>
#include <cerrno>
#include <exception>
#include <future>
#include <iostream>
#include <iterator>
#include <stdexcept>
#include <string>
#include <system_error>
#include <thread>
#include <utility>

#include <arpa/inet.h>
#include <sys/socket.h>

namespace {

/** Handed out when there's no upstream server, or it had nothing for us. */
const std::vector<std::uint8_t> placeholder_address{8, 8, 8, 8};
constexpr std::uint32_t placeholder_ttl = 60;
constexpr std::uint8_t not_implemented = 4;
constexpr std::uint8_t format_error = 1;

std::vector<std::uint8_t> reply(std::uint16_t id, std::uint8_t opcode, bool recursion_desired,
                                std::uint8_t response_code, std::vector<Message::Question> questions,
                                std::vector<Message::ResourceRecord> answers) {
    Message message{
            .header = {.id = id, .response = true, .opcode = opcode,
                       .recursion_desired = recursion_desired, .response_code = response_code},
            .questions = std::move(questions),
            .answers = std::move(answers)};
    return message.to_bytes();
}

/** "127.0.0.1:53000", for log messages. */
std::string describe(const sockaddr_in& address) {
    std::array<char, INET_ADDRSTRLEN> text{};
    ::inet_ntop(AF_INET, &address.sin_addr, text.data(), text.size());
    return std::string(text.data()) + ":" + std::to_string(ntohs(address.sin_port));
}

/** One write per line, so lines from different threads don't get mixed together. */
void log_error(const sockaddr_in& client, const char* what) {
    std::cerr << ("Couldn't answer " + describe(client) + ": " + what + "\n");
}

} // namespace

Server::Server(std::optional<Forwarder> forwarder) : forwarder_(std::move(forwarder)) {}

void Server::serve(std::uint16_t port) {
    UdpSocket socket(AF_INET);
    sockaddr_in address{};
    address.sin_family = AF_INET;
    address.sin_port = htons(port);
    address.sin_addr.s_addr = htonl(INADDR_ANY);
    if (::bind(socket.fd(), reinterpret_cast<const sockaddr*>(&address), sizeof address) < 0) {
        throw_errno("bind");
    }
    std::cout << "Listening on UDP port " << port << std::endl;

    while (true) {
        std::vector<std::uint8_t> request(4096);
        sockaddr_in client{};
        socklen_t client_length = sizeof client;
        ssize_t received = ::recvfrom(socket.fd(), request.data(), request.size(), 0,
                                      reinterpret_cast<sockaddr*>(&client), &client_length);
        if (received < 0) {
            if (errno == EINTR) {
                continue;
            }
            throw_errno("recvfrom");
        }
        request.resize(static_cast<std::size_t>(received));
        // Forwarding can take a while, so don't make other clients wait behind it.
        try {
            std::thread([this, fd = socket.fd(), request = std::move(request), client] {
                respond(fd, request, client);
            }).detach();
        } catch (const std::system_error& e) {
            log_error(client, e.what()); // out of threads: drop this one rather than stop serving
        }
    }
}

void Server::respond(int socket, std::span<const std::uint8_t> request, const sockaddr_in& client) const {
    // Anything that escapes a std::thread ends the whole process, so every failure stops here.
    try {
        auto reply = answer(request);
        if (reply && ::sendto(socket, reply->data(), reply->size(), 0, reinterpret_cast<const sockaddr*>(&client),
                              sizeof client) < 0) {
            throw_errno("sendto");
        }
    } catch (const std::exception& e) {
        log_error(client, e.what());
    }
}

std::optional<std::vector<std::uint8_t>> Server::answer(std::span<const std::uint8_t> request) const {
    Message query;
    try {
        query = Message::parse(request);
    } catch (const MalformedMessage&) {
        // We can still say "format error", as long as there's an ID to reply to.
        if (request.size() < 2) {
            return std::nullopt;
        }
        auto id = static_cast<std::uint16_t>(request[0] << 8 | request[1]);
        return reply(id, 0, false, format_error, {}, {});
    }

    const Message::Header& header = query.header;
    if (header.response) {
        return std::nullopt; // someone sent us a reply; answering it could start an endless back-and-forth
    }
    if (header.opcode != 0) {
        return reply(header.id, header.opcode, header.recursion_desired, not_implemented, query.questions, {});
    }

    // Ask about every question at once, so that several questions take no
    // longer than one. The answers still go out in question order.
    std::vector<std::future<std::vector<Message::ResourceRecord>>> pending;
    for (const Message::Question& question : query.questions) {
        pending.push_back(std::async(std::launch::async, [this, &question, &header] {
            return answers_for(question, header.recursion_desired);
        }));
    }
    // If one lookup fails, the others still run to the end before this returns:
    // a future from std::async waits for its thread when it's destroyed.
    std::vector<Message::ResourceRecord> answers;
    for (auto& future : pending) {
        std::vector<Message::ResourceRecord> records;
        try {
            records = future.get();
        } catch (const std::exception&) {
            throw std::runtime_error("couldn't resolve a question");
        }
        answers.insert(answers.end(), std::make_move_iterator(records.begin()), std::make_move_iterator(records.end()));
    }
    return reply(header.id, 0, header.recursion_desired, 0, query.questions, std::move(answers));
}

std::vector<Message::ResourceRecord> Server::answers_for(const Message::Question& question,
                                                         bool recursion_desired) const {
    if (forwarder_) {
        auto upstream = forwarder_->resolve(question, recursion_desired);
        if (upstream && !upstream->empty()) {
            return std::move(*upstream);
        }
    }
    // Nobody to ask, or they didn't know: answer A questions with a fixed address.
    if (question.type == Message::type_a && question.question_class == Message::class_in) {
        return {{question.name, Message::type_a, Message::class_in, placeholder_ttl, placeholder_address}};
    }
    return {};
}
