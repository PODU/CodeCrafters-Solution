#define _GNU_SOURCE
#include "forwarder.h"

#include <errno.h>
#include <netdb.h>
#include <netinet/in.h>
#include <poll.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

// Clients usually give up after about two seconds, so leave time to answer them anyway.
#define TIMEOUT_MILLIS 1000

void forwarder_init(Forwarder *forwarder, const char *host, int port) {
    *forwarder = (Forwarder) { 0 };
    // Seeds the query IDs. glibc's random() is safe to call from several threads.
    srandom((unsigned) time(NULL) ^ (unsigned) getpid());

    // Java accepted an IPv6 address in brackets, like [::1], so this does too.
    size_t length = strlen(host);
    char *copy = xmalloc(length + 1);
    memcpy(copy, host, length + 1);
    char *name = copy;
    if (length >= 2 && name[0] == '[' && name[length - 1] == ']') {
        name[length - 1] = '\0';
        name++;
    }
    struct addrinfo hints = { .ai_family = AF_UNSPEC, .ai_socktype = SOCK_DGRAM };
    struct addrinfo *results;
    // With no host, getaddrinfo gives the loopback address, as Java did for "".
    if (getaddrinfo(name[0] == '\0' ? NULL : name, "0", &hints, &results) == 0) {
        // Prefer IPv4, as Java does by default.
        struct addrinfo *chosen = results;
        for (struct addrinfo *result = results; result != NULL; result = result->ai_next) {
            if (result->ai_family == AF_INET) {
                chosen = result;
                break;
            }
        }
        memcpy(&forwarder->address, chosen->ai_addr, chosen->ai_addrlen);
        forwarder->address_length = chosen->ai_addrlen;
        if (chosen->ai_family == AF_INET) {
            ((struct sockaddr_in *) &forwarder->address)->sin_port = htons((uint16_t) port);
        } else {
            ((struct sockaddr_in6 *) &forwarder->address)->sin6_port = htons((uint16_t) port);
        }
        forwarder->resolved = true;
        freeaddrinfo(results);
    }
    free(copy);
}

static long long now_millis(void) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (long long) now.tv_sec * 1000 + now.tv_nsec / 1000000;
}

/** Waits for a reply with our ID. Leaves answers empty if none comes before the deadline. */
static bool receive_reply(int fd, uint16_t id, Records *answers) {
    unsigned char buffer[4096];
    long long deadline = now_millis() + TIMEOUT_MILLIS;
    long long remaining;
    // Stray packets don't get to stretch the wait past the deadline.
    while ((remaining = deadline - now_millis()) > 0) {
        struct pollfd waiting = { .fd = fd, .events = POLLIN };
        int ready = poll(&waiting, 1, (int) remaining);
        if (ready == 0) {
            return true; // timed out
        }
        if (ready < 0) {
            if (errno == EINTR) {
                continue;
            }
            return false;
        }
        ssize_t length = recv(fd, buffer, sizeof buffer, 0);
        if (length < 0) {
            return false;
        }
        Message reply;
        if (!message_parse(buffer, (size_t) length, &reply)) {
            continue; // garbled
        }
        if (reply.header.response && reply.header.id == id) {
            records_move(answers, &reply.answers);
            message_free(&reply);
            return true;
        }
        message_free(&reply);
    }
    return true;
}

bool forwarder_resolve(const Forwarder *forwarder, const Question *question, bool recursion_desired,
                       Records *answers) {
    *answers = (Records) { 0 };
    if (!forwarder->resolved) {
        return false;
    }
    // A fresh ID for each query, so a late reply to some earlier query can't be mistaken for this one.
    uint16_t id = (uint16_t) (random() & 0xFFFF);
    Question only = *question; // borrowed: the query doesn't own it
    Message query = {
        .header = { .id = id, .recursion_desired = recursion_desired },
        .questions = &only,
        .question_count = 1,
    };
    Buffer bytes = { 0 };
    if (!message_write(&query, &bytes, NULL)) {
        buffer_free(&bytes);
        return false;
    }

    // Each query gets its own socket, so replies can't get mixed up between threads.
    int fd = socket(forwarder->address.ss_family, SOCK_DGRAM, 0);
    if (fd < 0) {
        buffer_free(&bytes);
        return false;
    }
    bool ok = sendto(fd, bytes.data, bytes.length, 0, (const struct sockaddr *) &forwarder->address,
                     forwarder->address_length) >= 0
            && receive_reply(fd, id, answers);
    buffer_free(&bytes);
    close(fd);
    return ok;
}
