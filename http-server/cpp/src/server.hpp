#pragma once

#include "routes.hpp"

class Socket;

/** Accepts TCP connections and serves HTTP requests on them, one thread per connection. */
class Server {
public:
    explicit Server(Routes routes);

    /** Runs until something goes wrong with the listening socket, then throws std::system_error. */
    [[noreturn]] void serve(int port);

private:
    void handle_connection(Socket& socket) const;

    Routes routes_;
};
