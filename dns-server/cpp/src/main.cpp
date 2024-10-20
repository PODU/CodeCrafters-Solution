#include "forwarder.hpp"
#include "server.hpp"

#include <charconv>
#include <cstdint>
#include <cstdlib>
#include <exception>
#include <iostream>
#include <optional>
#include <stdexcept>
#include <string>
#include <string_view>
#include <utility>

namespace {

constexpr std::uint16_t default_port = 2053;

/** PORT overrides the port, so several servers can be tested side by side. */
std::uint16_t port() {
    const char* value = std::getenv("PORT");
    if (value == nullptr) {
        return default_port;
    }
    std::string_view text(value);
    std::uint16_t parsed = 0;
    const char* end = text.data() + text.size();
    auto [stopped, error] = std::from_chars(text.data(), end, parsed);
    return error == std::errc{} && stopped == end ? parsed : default_port;
}

/** "1.2.3.4:53". The port is split off at the last colon, and is 53 if there's no colon. */
Forwarder parse_resolver(std::string_view address) {
    auto colon = address.rfind(':');
    if (colon == std::string_view::npos) {
        return Forwarder(std::string(address), 53);
    }
    std::string_view port_text = address.substr(colon + 1);
    std::uint16_t port = 0;
    const char* end = port_text.data() + port_text.size();
    auto [stopped, error] = std::from_chars(port_text.data(), end, port);
    if (error != std::errc{} || stopped != end) {
        throw std::invalid_argument("bad port in --resolver " + std::string(address));
    }
    return Forwarder(std::string(address.substr(0, colon)), port);
}

} // namespace

/** ./your_program.sh [--resolver <ip>:<port>] */
int main(int argc, char* argv[]) {
    std::optional<Forwarder> forwarder;
    for (int i = 1; i < argc; ++i) {
        if (std::string_view(argv[i]) == "--resolver" && i + 1 < argc) {
            try {
                forwarder = parse_resolver(argv[++i]);
            } catch (const std::invalid_argument& e) {
                std::cerr << e.what() << '\n';
                return 1;
            }
        } else {
            std::cerr << "usage: ./your_program.sh [--resolver <ip>:<port>]\n";
            return 1;
        }
    }

    Server server{std::move(forwarder)};
    try {
        server.serve(port());
    } catch (const std::exception& e) {
        std::cerr << "Server stopped: " << e.what() << '\n';
        // exit() rather than return: the server must outlive the request threads still running.
        std::exit(1);
    }
}
