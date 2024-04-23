#pragma once

#include <string>

/// A listening TCP socket on every interface (IPv6 dual-stack when available, else IPv4).
int openListener(int port);

/// A TCP connection to host:port. Throws std::runtime_error when it can't connect.
int connectTo(const std::string& host, int port);

/// Turns off Nagle's algorithm, so small replies go out at once.
void setNoDelay(int fd);
