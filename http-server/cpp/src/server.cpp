#include "server.hpp"

#include "socket.hpp"

#include <cerrno>
#include <chrono>
#include <cstdint>
#include <iostream>
#include <optional>
#include <system_error>
#include <thread>
#include <utility>

#include <arpa/inet.h>
#include <netinet/in.h>
#include <sys/socket.h>

namespace {

/** How long a kept-alive connection may sit idle before we close it. */
constexpr std::chrono::seconds idle_timeout{30};

[[noreturn]] void fail(const char* what) {
    throw std::system_error(errno, std::generic_category(), what);
}

} // namespace

Server::Server(Routes routes) : routes_(std::move(routes)) {}

void Server::serve(int port) {
    int listener = ::socket(AF_INET, SOCK_STREAM, 0);
    if (listener < 0) {
        fail("socket");
    }
    // The tester restarts the program often. Without SO_REUSEADDR, binding
    // can fail while the previous run's sockets are still winding down.
    int reuse = 1;
    if (::setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &reuse, sizeof reuse) < 0) {
        fail("setsockopt");
    }
    sockaddr_in address{};
    address.sin_family = AF_INET;
    address.sin_addr.s_addr = htonl(INADDR_ANY);
    address.sin_port = htons(static_cast<std::uint16_t>(port));
    if (::bind(listener, reinterpret_cast<sockaddr*>(&address), sizeof address) < 0) {
        fail("bind");
    }
    if (::listen(listener, SOMAXCONN) < 0) {
        fail("listen");
    }
    std::cout << "Listening on port " << port << std::endl;

    while (true) {
        int client = ::accept(listener, nullptr, nullptr);
        if (client < 0) {
            if (errno == EINTR) {
                continue;
            }
            fail("accept");
        }
        std::thread([this, client] {
            Socket socket(client);
            handle_connection(socket);
        }).detach();
    }
}

void Server::handle_connection(Socket& socket) const {
    try {
        socket.set_read_timeout(idle_timeout);
        while (true) {
            std::optional<Request> request;
            try {
                request = Request::read(socket);
            } catch (const BadRequest& e) {
                Response(e.status).header("Connection", "close").write_to(socket, true);
                return;
            }
            if (!request) {
                return; // the client hung up
            }

            bool keep_alive = request->keep_alive();
            Response response(500);
            try {
                response = routes_.handle(*request);
                if (response.has_body() && accepts_gzip(*request)) {
                    response.gzip();
                }
            } catch (const std::exception& e) {
                std::cerr << "Error handling " + request->method + " " + request->target + ": " + e.what() + "\n";
                response = Response(500);
            }
            if (!keep_alive) {
                response.header("Connection", "close");
            } else if (request->version == "HTTP/1.0") {
                response.header("Connection", "keep-alive"); // 1.0 clients need to be told it stays open
            }
            response.write_to(socket, request->method != "HEAD");
            if (!keep_alive) {
                return;
            }
        }
    } catch (const SocketError&) {
        // The client went away mid-request or mid-response, or sat idle too long. Nothing to tell them.
    } catch (const std::exception& e) {
        // Anything else ends just this connection. Letting it escape the thread would end the whole server.
        std::cerr << std::string("Connection failed: ") + e.what() + "\n";
    }
}
