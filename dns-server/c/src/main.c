#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "forwarder.h"
#include "server.h"
#include "util.h"

#define DEFAULT_PORT 2053

/**
 * "1.2.3.4:53". The port is split off at the last colon. Returns false if the
 * port isn't a number from 0 to 65535, where Java would have thrown.
 */
static bool parse_address(char *address, const char **host, int *port) {
    char *colon = strrchr(address, ':');
    *host = address;
    if (colon == NULL) {
        *port = 53;
        return true;
    }
    if (!parse_int(colon + 1, port) || *port < 0 || *port > 65535) {
        return false;
    }
    *colon = '\0';
    return true;
}

/** ./your_program.sh [--resolver <ip>:<port>] */
int main(int argc, char **argv) {
    // Print without buffering, so the tester sees "Listening on UDP port" right away.
    setbuf(stdout, NULL);
    setbuf(stderr, NULL);

    Forwarder forwarder;
    bool forwarding = false;
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--resolver") == 0 && i + 1 < argc) {
            const char *host;
            int port;
            if (!parse_address(argv[++i], &host, &port)) {
                fprintf(stderr, "bad port in resolver address %s\n", argv[i]);
                return 1;
            }
            forwarder_init(&forwarder, host, port);
            forwarding = true;
        } else {
            fprintf(stderr, "usage: ./your_program.sh [--resolver <ip>:<port>]\n");
            return 1;
        }
    }
    // PORT lets several copies run side by side locally. CodeCrafters never sets it.
    const char *port = getenv("PORT");

    server_serve(forwarding ? &forwarder : NULL, port == NULL ? DEFAULT_PORT : atoi(port));
    fprintf(stderr, "Server stopped: %s\n", strerror(errno));
    return 1;
}
