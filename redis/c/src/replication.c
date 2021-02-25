/*
 * Both sides of replication. The master side handles handshakes, forwards
 * writes, and answers WAIT. The replica side connects to its master, does the
 * handshake, and then applies whatever the master sends.
 */
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/types.h>
#include <unistd.h>

#include "commands.h"

#define REPLICATION_ID "8371b4fb1155b71f4a04d3e1bc3e18c4a990aeeb"

/* A snapshot of an empty database, sent to every new replica. Taken from real Redis 7.2. */
static const unsigned char EMPTY_SNAPSHOT[] = {
    0x52, 0x45, 0x44, 0x49, 0x53, 0x30, 0x30, 0x31, 0x31, 0xfa, 0x09, 0x72, 0x65, 0x64, 0x69, 0x73,
    0x2d, 0x76, 0x65, 0x72, 0x05, 0x37, 0x2e, 0x32, 0x2e, 0x30, 0xfa, 0x0a, 0x72, 0x65, 0x64, 0x69,
    0x73, 0x2d, 0x62, 0x69, 0x74, 0x73, 0xc0, 0x40, 0xfa, 0x05, 0x63, 0x74, 0x69, 0x6d, 0x65, 0xc2,
    0x6d, 0x08, 0xbc, 0x65, 0xfa, 0x08, 0x75, 0x73, 0x65, 0x64, 0x2d, 0x6d, 0x65, 0x6d, 0xc2, 0xb0,
    0xc4, 0x10, 0x00, 0xfa, 0x08, 0x61, 0x6f, 0x66, 0x2d, 0x62, 0x61, 0x73, 0x65, 0xc0, 0x00, 0xff,
    0xf0, 0x6e, 0x3b, 0xfe, 0xc0, 0xff, 0x5a, 0xa2,
};

static const char GET_ACK[] = "*3\r\n$8\r\nREPLCONF\r\n$6\r\nGETACK\r\n$1\r\n*\r\n";

static bool is_replica;
static Client **replicas; /* each holds a reference */
static size_t nreplicas, capreplicas;
static int64_t offset; /* how many bytes we've streamed to replicas since starting up */

void repl_init(bool replica) {
    is_replica = replica;
}

void repl_info(Buf *out) {
    buf_printf(out,
               "# Replication\r\n"
               "role:%s\r\n"
               "connected_slaves:%zu\r\n"
               "master_replid:" REPLICATION_ID "\r\n"
               "master_repl_offset:%lld\r\n",
               is_replica ? "slave" : "master", nreplicas, (long long)offset);
}

Status cmd_replconf(Client *c, Cmd *cmd, Buf *out) {
    if (cmd->argc < 2) {
        return ST_ARGS;
    }
    if (str_eq_nocase(&cmd->argv[1], "ACK")) {
        // A replica answering our GETACK. WAIT might be waiting for exactly this.
        if (cmd->argc < 3) {
            return ST_ARGS;
        }
        long long acked;
        if (!parse_ll(cmd->argv[2].p, cmd->argv[2].len, &acked)) {
            return ST_NOT_INT;
        }
        c->acked_offset = acked;
        db_notify();
        return ST_NONE;
    }
    resp_simple(out, "OK"); // listening-port and capa are only informational
    return ST_OK;
}

/*
 * We always do a full resync: say so, then send the whole (empty) snapshot.
 * The reply goes out right here, under the lock, so that no propagated write
 * can overtake it.
 */
Status cmd_psync(Client *c, Cmd *cmd, Buf *out) {
    (void)cmd;
    (void)out;
    if (nreplicas == capreplicas) {
        capreplicas = capreplicas ? capreplicas * 2 : 4;
        replicas = xrealloc(replicas, capreplicas * sizeof(Client *));
    }
    replicas[nreplicas++] = c;
    client_retain(c);

    Buf reply = {0};
    buf_printf(&reply, "+FULLRESYNC " REPLICATION_ID " %lld\r\n$%zu\r\n", (long long)offset, sizeof EMPTY_SNAPSHOT);
    buf_append(&reply, EMPTY_SNAPSHOT, sizeof EMPTY_SNAPSHOT);
    client_send(c, reply.data, reply.len);
    buf_free(&reply);
    return ST_NONE;
}

void repl_propagate(int argc, const Str *argv) {
    if (nreplicas == 0) {
        return;
    }
    Buf encoded = {0};
    resp_command(&encoded, argc, argv);
    for (size_t i = 0; i < nreplicas; i++) {
        client_send(replicas[i], encoded.data, encoded.len);
    }
    offset += (int64_t)encoded.len;
    buf_free(&encoded);
}

void repl_forget(Client *c) {
    size_t kept = 0;
    for (size_t i = 0; i < nreplicas; i++) {
        if (replicas[i] == c) {
            client_release(c); // never the last reference: the connection still holds one
        } else {
            replicas[kept++] = replicas[i];
        }
    }
    nreplicas = kept;
}

static long long caught_up(int64_t target) {
    long long count = 0;
    for (size_t i = 0; i < nreplicas; i++) {
        if (replicas[i]->acked_offset >= target) {
            count++;
        }
    }
    return count;
}

/* WAIT numreplicas timeout: how many replicas have everything we've sent so far? */
Status cmd_wait(Client *c, Cmd *cmd, Buf *out) {
    (void)c;
    if (cmd->argc < 3) {
        return ST_ARGS;
    }
    int wanted;
    long long timeout;
    if (!parse_int(cmd->argv[1].p, cmd->argv[1].len, &wanted) ||
        !parse_ll(cmd->argv[2].p, cmd->argv[2].len, &timeout)) {
        return ST_NOT_INT;
    }

    // Nothing's been written yet, so every replica is trivially up to date.
    if (offset == 0 || nreplicas == 0) {
        resp_int(out, (long long)nreplicas);
        return ST_OK;
    }

    int64_t target = offset;
    for (size_t i = 0; i < nreplicas; i++) {
        client_send(replicas[i], GET_ACK, sizeof GET_ACK - 1);
    }
    offset += (int64_t)(sizeof GET_ACK - 1);

    int64_t deadline = timeout == 0 ? -1 : now_ms() + timeout;
    while (caught_up(target) < wanted) {
        if (deadline >= 0 && deadline - now_ms() <= 0) {
            break;
        }
        db_wait(deadline);
    }
    resp_int(out, caught_up(target));
    return ST_OK;
}

/* The replica side: connecting to a master and following it. */

typedef struct {
    char *host;
    char *port;
    int our_port;
} LinkArgs;

static int connect_to(const char *host, const char *port) {
    struct addrinfo hints;
    memset(&hints, 0, sizeof hints);
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    struct addrinfo *found = NULL;
    if (getaddrinfo(host, port, &hints, &found) != 0) {
        return -1;
    }
    int fd = -1;
    for (struct addrinfo *a = found; a != NULL; a = a->ai_next) {
        fd = socket(a->ai_family, a->ai_socktype, a->ai_protocol);
        if (fd < 0) {
            continue;
        }
        if (connect(fd, a->ai_addr, a->ai_addrlen) == 0) {
            break;
        }
        close(fd);
        fd = -1;
    }
    freeaddrinfo(found);
    return fd;
}

static bool send_all(int fd, const char *data, size_t len) {
    while (len > 0) {
        ssize_t n = send(fd, data, len, MSG_NOSIGNAL);
        if (n <= 0) {
            return false;
        }
        data += n;
        len -= (size_t)n;
    }
    return true;
}

/* Sends a command made of C strings and waits for the one-line answer. */
static bool step(int fd, Reader *reader, Buf *line, int argc, const char **words) {
    Str argv[4];
    for (int i = 0; i < argc; i++) {
        argv[i].p = (char *)words[i];
        argv[i].len = strlen(words[i]);
    }
    Buf encoded = {0};
    resp_command(&encoded, argc, argv);
    bool ok = send_all(fd, encoded.data, encoded.len);
    buf_free(&encoded);
    return ok && reader_line(reader, line) == 1;
}

static bool is_getack(const Cmd *cmd) {
    return cmd->argc >= 2 && str_eq_nocase(&cmd->argv[0], "REPLCONF") && str_eq_nocase(&cmd->argv[1], "GETACK");
}

/*
 * From here on the master streams its writes. We apply them without replying,
 * except to GETACK, which asks how many bytes we've processed so far.
 */
static void follow_master(Client *master, Reader *reader) {
    int64_t processed = 0;
    for (;;) {
        uint64_t before = reader->consumed;
        Cmd cmd;
        if (reader_command(reader, &cmd) != 1) {
            return;
        }
        if (is_getack(&cmd)) {
            // The answer leaves out this GETACK itself, which is still being processed.
            char number[32];
            int n = snprintf(number, sizeof number, "%lld", (long long)processed);
            Str ack[3] = {{"REPLCONF", 8}, {"ACK", 3}, {number, (size_t)n}};
            Buf reply = {0};
            resp_command(&reply, 3, ack);
            client_send(master, reply.data, reply.len);
            buf_free(&reply);
        } else if (cmd.argc > 0) {
            commands_execute_from_master(master, &cmd);
        }
        cmd_free(&cmd);
        processed += (int64_t)(reader->consumed - before);
    }
}

/* Handshake, snapshot, then follow the master until the connection drops. Closes fd. */
static void run_link(int fd, int listen_port) {
    int one = 1;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);

    Reader reader;
    reader_init(&reader, fd);
    Buf line = {0};
    char our_port[16];
    snprintf(our_port, sizeof our_port, "%d", listen_port);

    // Each step waits for the master's answer before moving on.
    const char *ping[] = {"PING"};
    const char *port[] = {"REPLCONF", "listening-port", our_port};
    const char *capa[] = {"REPLCONF", "capa", "psync2"};
    const char *psync[] = {"PSYNC", "?", "-1"};
    bool ok = step(fd, &reader, &line, 1, ping) && step(fd, &reader, &line, 3, port) &&
              step(fd, &reader, &line, 3, capa) && step(fd, &reader, &line, 3, psync); // +FULLRESYNC <id> <offset>

    // Then the snapshot: like a bulk string, minus the trailing \r\n. Whatever
    // follows it in the same packet stays buffered in the reader.
    long long length = -1;
    if (ok) {
        Buf header = {0};
        ok = reader_line(&reader, &header) == 1 && header.len > 1 && header.data[0] == '$' &&
             parse_ll(header.data + 1, header.len - 1, &length) && length >= 0;
        buf_free(&header);
    }
    if (ok) {
        Buf snapshot = {0};
        ok = reader_exact(&reader, (size_t)length, &snapshot) == 1;
        if (ok) {
            pthread_mutex_lock(&g_lock);
            if (rdb_load_bytes((const unsigned char *)snapshot.data, snapshot.len) != 0) {
                fprintf(stderr, "Couldn't read the master's snapshot\n");
            }
            pthread_mutex_unlock(&g_lock);
        }
        buf_free(&snapshot);
    }
    buf_free(&line);

    if (ok) {
        Client *master = client_new(fd, true);
        follow_master(master, &reader);
        commands_disconnected(master); // closes the socket
    } else {
        close(fd);
    }
    reader_free(&reader);
    fprintf(stderr, "Lost the connection to the master\n");
}

static void *replica_link(void *arg) {
    LinkArgs *link = arg;
    int fd = connect_to(link->host, link->port);
    if (fd < 0) {
        fprintf(stderr, "Couldn't connect to the master at %s:%s\n", link->host, link->port);
    } else {
        run_link(fd, link->our_port);
    }
    free(link->host);
    free(link->port);
    free(link);
    return NULL;
}

void repl_start_link(const char *replica_of, int our_port) {
    // "host port", with any amount of whitespace around and between.
    char host[256] = "";
    char port[32] = "";
    if (sscanf(replica_of, "%255s %31s", host, port) != 2) {
        fprintf(stderr, "Bad --replicaof value: %s\n", replica_of);
        return;
    }
    LinkArgs *link = xmalloc(sizeof(LinkArgs));
    link->host = str_cstr(host).p;
    link->port = str_cstr(port).p;
    link->our_port = our_port;

    pthread_t thread;
    if (pthread_create(&thread, NULL, replica_link, link) != 0) {
        free(link->host);
        free(link->port);
        free(link);
        return;
    }
    pthread_detach(thread);
}
