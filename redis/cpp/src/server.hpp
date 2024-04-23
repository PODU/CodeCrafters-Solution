#pragma once

class Commands;
class Config;

/// Accepts connections and gives each one its own thread.
class Server {
public:
    Server(const Config& config, Commands& commands);

    /// Listens forever.
    [[noreturn]] void run();

private:
    void serve(int fd);

    const Config& config_;
    Commands& commands_;
};
