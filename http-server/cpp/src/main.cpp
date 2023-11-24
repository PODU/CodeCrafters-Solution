#include "routes.hpp"
#include "server.hpp"

#include <charconv>
#include <cstdlib>
#include <exception>
#include <filesystem>
#include <iostream>
#include <optional>
#include <string_view>

namespace {

constexpr int default_port = 4221;

/** PORT overrides the port, so several servers can be tested side by side. */
int port() {
    const char* value = std::getenv("PORT");
    if (value == nullptr) {
        return default_port;
    }
    std::string_view text(value);
    int parsed = 0;
    const char* end = text.data() + text.size();
    auto [stopped, error] = std::from_chars(text.data(), end, parsed);
    return error == std::errc{} && stopped == end ? parsed : default_port;
}

} // namespace

/** ./your_program.sh [--directory <dir>] */
int main(int argc, char* argv[]) {
    std::optional<std::filesystem::path> directory;
    for (int i = 1; i < argc; ++i) {
        if (std::string_view(argv[i]) == "--directory" && i + 1 < argc) {
            directory = argv[++i];
        } else {
            std::cerr << "usage: ./your_program.sh [--directory <dir>]\n";
            return 1;
        }
    }

    try {
        Server server{Routes{directory}};
        server.serve(port());
    } catch (const std::exception& e) {
        std::cerr << "Server stopped: " << e.what() << '\n';
        return 1;
    }
}
