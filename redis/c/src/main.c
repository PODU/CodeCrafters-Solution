#include <signal.h>
#include <stdio.h>

#include "commands.h"
#include "config.h"

int main(int argc, char **argv) {
    setbuf(stdout, NULL);
    setbuf(stderr, NULL);
    // A client hanging up while we write to it must not kill the server.
    signal(SIGPIPE, SIG_IGN);

    config_init(argc, argv);
    commands_init();
    commands_restore();
    return server_run();
}
