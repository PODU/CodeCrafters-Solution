#ifndef REDIS_SHA256_H
#define REDIS_SHA256_H

#include <stddef.h>

/* Writes the SHA-256 of data as 64 lowercase hex digits plus a NUL. */
void sha256_hex(const void *data, size_t len, char hex[65]);

#endif
