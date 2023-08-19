/* TCP plumbing shared by the tracker client and peer connections, on plain POSIX sockets. */
#ifndef BITTORRENT_NET_H
#define BITTORRENT_NET_H

#include <stdbool.h>
#include <stddef.h>
#include <sys/types.h>

/**
 * Connects to host:port, giving up after connect_timeout_ms. Reads then time
 * out after read_timeout_ms of silence. Returns the socket, or -1 with last_error().
 */
int net_connect(const char *host, int port, int connect_timeout_ms, int read_timeout_ms);

bool net_send_all(int socket, const void *data, size_t length);

/** Like recv(), but retries on EINTR and reports errors (including timeouts) through last_error(). */
ssize_t net_receive(int socket, void *data, size_t length);

void net_close(int socket);

#endif
