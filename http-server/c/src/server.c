#define _GNU_SOURCE
#include "server.h"

#include <errno.h>
#include <netinet/in.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>

#include "util.h"

/** How long a kept-alive connection may sit idle before we close it. */
#define IDLE_TIMEOUT_SECONDS 30

typedef struct {
    const Routes *routes;
    int fd;
} Connection;

static void serve_connection(const Routes *routes, int fd) {
    // Reads that wait longer than this fail, which ends the connection below.
    struct timeval timeout = { .tv_sec = IDLE_TIMEOUT_SECONDS, .tv_usec = 0 };
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof timeout);
    Reader in;
    reader_init(&in, fd);
    while (true) {
        Request request;
        int status;
        ReadResult result = request_read(&in, &request, &status);
        if (result == READ_BAD) {
            Response response;
            response_init(&response, status);
            response_header(&response, "Connection", "close");
            response_write(fd, &response, true);
            return;
        }
        if (result != READ_OK) {
            return; // the client hung up, went idle, or went away mid-request
        }

        bool keep_alive = request_keep_alive(&request);
        Response response;
        bool handled = routes_handle(routes, &request, &response);
        if (handled && response_has_body(&response) && routes_accepts_gzip(&request)) {
            handled = response_gzip(&response);
        }
        if (!handled) {
            fprintf(stderr, "Error handling %s %s: %s\n", request.method, request.target, strerror(errno));
            response_free(&response);
            response_init(&response, 500);
        }
        if (!keep_alive) {
            response_header(&response, "Connection", "close");
        } else if (strcmp(request.version, "HTTP/1.0") == 0) {
            response_header(&response, "Connection", "keep-alive"); // 1.0 clients need to be told it stays open
        }
        bool written = response_write(fd, &response, strcmp(request.method, "HEAD") != 0);
        response_free(&response);
        request_free(&request);
        if (!written || !keep_alive) {
            return; // a failed write means the client went away; there's nothing to tell them
        }
    }
}

static void *connection_thread(void *argument) {
    Connection *connection = argument;
    serve_connection(connection->routes, connection->fd);
    close(connection->fd);
    free(connection);
    return NULL;
}

void server_serve(const Routes *routes, int port) {
    // Writing to a socket the client already closed raises SIGPIPE, which would
    // kill the whole server. Ignored, it becomes an EPIPE error on that one write.
    signal(SIGPIPE, SIG_IGN);

    int server_fd = socket(AF_INET, SOCK_STREAM, 0);
    if (server_fd < 0) {
        return;
    }
    struct sockaddr_in address = {
        .sin_family = AF_INET,
        .sin_port = htons((uint16_t) port),
        .sin_addr = { .s_addr = htonl(INADDR_ANY) },
    };
    // The tester restarts the program often. Without SO_REUSEADDR, binding
    // can fail while the previous run's sockets are still winding down.
    int reuse = 1;
    if (setsockopt(server_fd, SOL_SOCKET, SO_REUSEADDR, &reuse, sizeof reuse) != 0
            || bind(server_fd, (struct sockaddr *) &address, sizeof address) != 0
            || listen(server_fd, SOMAXCONN) != 0) {
        int error = errno;
        close(server_fd);
        errno = error;
        return;
    }
    printf("Listening on port %d\n", port);

    pthread_attr_t attributes;
    pthread_attr_init(&attributes);
    // Nobody joins connection threads, so let each one clean up after itself when it ends.
    pthread_attr_setdetachstate(&attributes, PTHREAD_CREATE_DETACHED);
    while (true) {
        int client_fd = accept(server_fd, NULL, NULL);
        if (client_fd < 0) {
            if (errno == EINTR) {
                continue;
            }
            int error = errno;
            pthread_attr_destroy(&attributes);
            close(server_fd);
            errno = error;
            return;
        }
        Connection *connection = xmalloc(sizeof *connection);
        connection->routes = routes;
        connection->fd = client_fd;
        pthread_t thread;
        int error = pthread_create(&thread, &attributes, connection_thread, connection);
        if (error != 0) {
            fprintf(stderr, "Couldn't start a thread for a connection: %s\n", strerror(error));
            close(client_fd);
            free(connection);
        }
    }
}
