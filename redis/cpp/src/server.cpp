#include "server.hpp"

#include <sys/socket.h>
#include <unistd.h>

#include <cerrno>
#include <chrono>
#include <exception>
#include <functional>
#include <memory>
#include <stdexcept>
#include <string>
#include <system_error>
#include <thread>
#include <vector>

#include "client.hpp"
#include "commands.hpp"
#include "config.hpp"
#include "net.hpp"
#include "replica_link.hpp"
#include "resp_reader.hpp"
#include "util.hpp"

Server::Server(const Config& config, Commands& commands) : config_(config), commands_(commands) {}

void Server::run() {
    int port = config_.port();
    int listener = openListener(port);

    // Listen first, then go and find the master.
    if (const std::string* replicaOf = config_.replicaOf()) {
        std::vector<std::string> master = splitWords(*replicaOf);
        if (master.size() < 2) {
            throw std::runtime_error("--replicaof needs \"host port\"");
        }
        auto masterPort = tryParseInt(master[1]);
        if (!masterPort) {
            throw std::runtime_error("bad master port: " + master[1]);
        }
        std::thread(runReplicaLink, master[0], *masterPort, port, std::ref(commands_)).detach();
    }

    while (true) {
        int fd = ::accept(listener, nullptr, nullptr);
        if (fd < 0) {
            if (errno != EINTR) {
                // Probably out of file descriptors. Give things a moment to settle.
                std::this_thread::sleep_for(std::chrono::milliseconds(10));
            }
            continue;
        }
        try {
            std::thread([this, fd] { serve(fd); }).detach();
        } catch (const std::system_error&) {
            ::close(fd);
        }
    }
}

void Server::serve(int fd) {
    setNoDelay(fd);
    std::shared_ptr<Client> client;
    try {
        client = std::make_shared<Client>(fd, commands_.passwordlessLogin());
    } catch (...) {
        ::close(fd);
        return;
    }

    try {
        RespReader reader(fd);
        while (std::optional<Args> command = reader.readCommand()) {
            if (command->empty()) {
                continue;
            }
            Reply reply = commands_.handle(*client, *command);
            if (reply) {
                client->send(*reply);
            }
        }
    } catch (...) {
        // A client vanishing mid-command is routine. Just let it go.
    }
    commands_.disconnected(*client);
    // The socket closes once the last reference to the client is gone.
}
