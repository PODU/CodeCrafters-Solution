#define _POSIX_C_SOURCE 200809L

#include "broker.h"

#include <errno.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

enum { MAX_REQUEST_SIZE = 64 * 1024 * 1024 };

typedef struct {
    int fd;
    const char *log_directory;
} Connection;

// Reads exactly `length` bytes. Returns false if the client hangs up or the read fails.
static bool read_fully(int fd, uint8_t *buffer, size_t length) {
    size_t done = 0;
    while (done < length) {
        ssize_t n = recv(fd, buffer + done, length - done, 0);
        if (n == 0) return false;
        if (n < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        done += (size_t)n;
    }
    return true;
}

static bool write_fully(int fd, const uint8_t *buffer, size_t length) {
    size_t done = 0;
    while (done < length) {
        ssize_t n = send(fd, buffer + done, length - done, MSG_NOSIGNAL);
        if (n < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        done += (size_t)n;
    }
    return true;
}

static bool parse_header(const uint8_t *message, size_t length, Request *request) {
    WireReader reader = wire_reader(message, length);
    request->api_key = wr_int16(&reader);
    request->api_version = wr_int16(&reader);
    request->correlation_id = wr_int32(&reader);
    const uint8_t *client_id;
    wr_nullable_string(&reader, &client_id);
    wr_skip_tagged_fields(&reader);
    request->body = reader;
    return !reader.failed;
}

// The response, size prefix first, then the response header, then the body.
static bool respond(Request *request, const char *log_directory, WireWriter *response) {
    ww_int32(response, 0); // size, filled in at the end
    ww_int32(response, request->correlation_id);
    bool ok;
    if (request->api_key == API_VERSIONS) {
        // ApiVersions always uses the old response header with no tagged fields, so
        // that even a client that doesn't know which versions we speak can read it.
        ok = api_versions_respond(request, response);
    } else if (request->api_key == API_DESCRIBE_TOPIC_PARTITIONS || request->api_key == API_FETCH ||
               request->api_key == API_PRODUCE) {
        ww_empty_tagged_fields(response);
        ClusterMetadata metadata = cluster_metadata_load(log_directory);
        if (request->api_key == API_DESCRIBE_TOPIC_PARTITIONS) {
            ok = describe_topic_partitions_respond(request, &metadata, response);
        } else if (request->api_key == API_FETCH) {
            ok = fetch_respond(request, &metadata, log_directory, response);
        } else {
            ok = produce_respond(request, &metadata, log_directory, response);
        }
        cluster_metadata_free(&metadata);
    } else {
        fprintf(stderr, "Dropping a connection: unsupported API key %d\n", request->api_key);
        return false;
    }
    if (!ok) {
        fprintf(stderr, "Dropping a connection: malformed request for API key %d\n", request->api_key);
        return false;
    }
    put_be32(response->data, (uint32_t)(response->length - 4));
    return true;
}

static void *serve(void *argument) {
    Connection connection = *(Connection *)argument;
    free(argument);
    uint8_t size_bytes[4];
    // The loop ends when the client hangs up between requests, which is how connections normally end.
    while (read_fully(connection.fd, size_bytes, 4)) {
        uint32_t size = be32(size_bytes);
        if (size > MAX_REQUEST_SIZE) {
            fprintf(stderr, "Dropping a connection: request of %u bytes\n", size);
            break;
        }
        uint8_t *message = malloc(size ? size : 1);
        if (!message || !read_fully(connection.fd, message, size)) {
            free(message);
            break;
        }
        Request request;
        WireWriter response = {0};
        bool ok = parse_header(message, size, &request);
        if (!ok) fprintf(stderr, "Dropping a connection: malformed request header\n");
        ok = ok && respond(&request, connection.log_directory, &response);
        ok = ok && write_fully(connection.fd, response.data, response.length);
        ww_free(&response);
        free(message);
        if (!ok) break;
    }
    close(connection.fd);
    return NULL;
}

int broker_run(int port, const char *log_directory) {
    int server_fd = socket(AF_INET, SOCK_STREAM, 0);
    if (server_fd < 0) {
        perror("socket");
        return 1;
    }
    // The tester restarts us often, so don't trip over the old socket.
    int reuse = 1;
    if (setsockopt(server_fd, SOL_SOCKET, SO_REUSEADDR, &reuse, sizeof reuse) < 0) {
        perror("setsockopt");
        return 1;
    }
    struct sockaddr_in address = {
        .sin_family = AF_INET,
        .sin_port = htons((uint16_t)port),
        .sin_addr = {htonl(INADDR_ANY)},
    };
    if (bind(server_fd, (struct sockaddr *)&address, sizeof address) != 0) {
        perror("bind");
        return 1;
    }
    if (listen(server_fd, 128) != 0) {
        perror("listen");
        return 1;
    }

    while (true) {
        int client_fd = accept(server_fd, NULL, NULL);
        if (client_fd < 0) {
            if (errno != EINTR) perror("accept");
            continue;
        }
        int no_delay = 1;
        setsockopt(client_fd, IPPROTO_TCP, TCP_NODELAY, &no_delay, sizeof no_delay);

        Connection *connection = malloc(sizeof *connection);
        pthread_t thread;
        if (!connection) {
            close(client_fd);
            continue;
        }
        *connection = (Connection){client_fd, log_directory};
        if (pthread_create(&thread, NULL, serve, connection) != 0) {
            perror("pthread_create");
            close(client_fd);
            free(connection);
            continue;
        }
        pthread_detach(thread);
    }
}
