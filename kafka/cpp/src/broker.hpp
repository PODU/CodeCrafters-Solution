#pragma once

#include <filesystem>

#include "apis.hpp"

// Listens for clients and answers their requests. Each connection gets its own
// thread, and requests on one connection are answered in order.
class Broker {
public:
    Broker(int port, std::filesystem::path log_directory) : port_(port), log_directory_(std::move(log_directory)) {}

    [[noreturn]] void run();

private:
    void serve(int fd) const;
    Bytes respond(Request &request) const;

    int port_;
    std::filesystem::path log_directory_;
};
