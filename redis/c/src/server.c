/* Accepts connections and gives each one its own thread. */
#include <errno.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

#include "commands.h"
#include "config.h"

static void *serve(void *arg) {
    int fd = (int)(intptr_t)arg;
    pthread_mutex_lock(&g_lock);
    Client *c = client_new(fd, acl_passwordless_login());
    pthread_mutex_unlock(&g_lock);

    Reader reader;
    reader_init(&reader, fd);
    Buf out = {0};
    for (;;) {
        Cmd cmd;
        // A client vanishing mid-command is routine. Just let it go.
        if (reader_command(&reader, &cmd) != 1) {
            break;
        }
        if (cmd.argc == 0) {
            cmd_free(&cmd);
            continue;
        }
        out.len = 0;
        if (commands_handle(c, &cmd, &out)) {
            client_send(c, out.data, out.len);
        }
        if (out.cap > (1u << 20)) {
            buf_free(&out); // don't hang on to the memory from one huge reply
        }
    }
    buf_free(&out);
    reader_free(&reader);
    commands_disconnected(c); // drops our reference, which closes the socket once nobody else needs it
    return NULL;
}

int server_run(void) {
    int port = config_port();
    int listener = socket(AF_INET, SOCK_STREAM, 0);
    if (listener < 0) {
        fprintf(stderr, "socket: %s\n", strerror(errno));
        return 1;
    }
    // The tester restarts us constantly, and this stops "address already in use".
    int reuse = 1;
    setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &reuse, sizeof reuse);

    struct sockaddr_in address;
    memset(&address, 0, sizeof address);
    address.sin_family = AF_INET;
    address.sin_port = htons((uint16_t)port);
    address.sin_addr.s_addr = htonl(INADDR_ANY);
    if (bind(listener, (struct sockaddr *)&address, sizeof address) != 0) {
        fprintf(stderr, "bind to port %d: %s\n", port, strerror(errno));
        return 1;
    }
    if (listen(listener, 128) != 0) {
        fprintf(stderr, "listen: %s\n", strerror(errno));
        return 1;
    }

    if (config_replica_of() != NULL) {
        repl_start_link(config_replica_of(), port);
    }

    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
    for (;;) {
        int fd = accept(listener, NULL, NULL);
        if (fd < 0) {
            if (errno == EMFILE || errno == ENFILE) {
                usleep(10000);
            }
            continue;
        }
        int one = 1;
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
        pthread_t thread;
        if (pthread_create(&thread, &attr, serve, (void *)(intptr_t)fd) != 0) {
            close(fd);
        }
    }
}
