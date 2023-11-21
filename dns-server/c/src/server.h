/*
 * Listens for DNS queries over UDP and answers each one on its own thread.
 */
#ifndef DNS_SERVER_SERVER_H
#define DNS_SERVER_SERVER_H

#include "forwarder.h"

/**
 * Serves forever. forwarder is NULL to answer everything ourselves.
 * Returns only if the socket fails, with errno set.
 */
void server_serve(const Forwarder *forwarder, int port);

#endif
