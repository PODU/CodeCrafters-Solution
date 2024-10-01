#include <filesystem>
#include <fstream>
#include <iostream>
#include <string>

#include "broker.hpp"

namespace {

constexpr int PORT = 9092;
constexpr const char *DEFAULT_LOG_DIRECTORY = "/tmp/kraft-combined-logs";

std::string trim(const std::string &text) {
    auto first = text.find_first_not_of(" \t\r\n");
    if (first == std::string::npos) return "";
    auto last = text.find_last_not_of(" \t\r\n");
    return text.substr(first, last - first + 1);
}

// Takes log.dirs from server.properties, the same place a real broker looks.
std::filesystem::path log_directory_from(const std::filesystem::path &properties_file) {
    std::ifstream properties(properties_file);
    std::string line;
    while (std::getline(properties, line)) {
        line = trim(line);
        if (line.empty() || line[0] == '#' || line[0] == '!') continue;
        auto separator = line.find_first_of("=:");
        if (separator == std::string::npos || trim(line.substr(0, separator)) != "log.dirs") continue;
        // log.dirs can list several directories. We only ever use the first.
        std::string value = line.substr(separator + 1);
        return trim(value.substr(0, value.find(',')));
    }
    return DEFAULT_LOG_DIRECTORY;
}

} // namespace

int main(int argc, char *argv[]) {
    std::cout << std::unitbuf;
    std::cerr << std::unitbuf;

    std::filesystem::path log_directory =
        argc > 1 ? log_directory_from(argv[1]) : std::filesystem::path(DEFAULT_LOG_DIRECTORY);
    try {
        Broker broker(PORT, log_directory);
        broker.run();
    } catch (const std::exception &e) {
        std::cerr << e.what() << '\n';
        return 1;
    }
}
