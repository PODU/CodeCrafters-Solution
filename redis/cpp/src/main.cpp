#include <csignal>
#include <exception>
#include <iostream>

#include "commands.hpp"
#include "config.hpp"
#include "server.hpp"

int main(int argc, char** argv) {
    std::cout << std::unitbuf;
    std::cerr << std::unitbuf;
    // Writing to a closed socket must fail with EPIPE, not kill the process.
    std::signal(SIGPIPE, SIG_IGN);

    try {
        Config config = Config::fromArgs(argc, argv);
        Commands commands(config);
        commands.restorePersistedData();
        Server(config, commands).run();
    } catch (const std::exception& e) {
        std::cerr << "Fatal: " << e.what() << std::endl;
        return 1;
    }
}
