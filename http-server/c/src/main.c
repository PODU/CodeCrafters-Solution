#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "routes.h"
#include "server.h"

#define DEFAULT_PORT 4221

/** ./your_program.sh [--directory <dir>] */
int main(int argc, char **argv) {
    // Print without buffering, so the tester sees "Listening on port" right away.
    setbuf(stdout, NULL);
    setbuf(stderr, NULL);

    const char *directory = NULL;
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--directory") == 0 && i + 1 < argc) {
            directory = argv[++i];
        } else {
            fprintf(stderr, "usage: ./your_program.sh [--directory <dir>]\n");
            return 1;
        }
    }
    // PORT lets several copies run side by side locally. CodeCrafters never sets it.
    const char *port = getenv("PORT");

    Routes routes;
    routes_init(&routes, directory);
    server_serve(&routes, port == NULL ? DEFAULT_PORT : atoi(port));
    fprintf(stderr, "Server stopped: %s\n", strerror(errno));
    return 1;
}
