/*
 * Passes questions on to another DNS server. That server only answers
 * messages with a single question in them, so each question goes on its own.
 */
#ifndef DNS_SERVER_FORWARDER_H
#define DNS_SERVER_FORWARDER_H

#include <stdbool.h>
#include <sys/socket.h>

#include "message.h"

typedef struct {
    struct sockaddr_storage address;
    socklen_t address_length;
    /* false if the host name didn't resolve. Every query then fails, as it did in Java. */
    bool resolved;
} Forwarder;

/** Looks up the upstream server. An empty host means this machine. */
void forwarder_init(Forwarder *forwarder, const char *host, int port);

/**
 * Asks the upstream server about one question. Its answers go in *answers,
 * which is left empty if it never replied. Returns false if the query
 * couldn't be sent or received at all.
 */
bool forwarder_resolve(const Forwarder *forwarder, const Question *question, bool recursion_desired,
                       Records *answers);

#endif
