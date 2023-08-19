/*
 * SHA-1 (FIPS 180-4), written by hand since the C standard library has none.
 * BitTorrent uses it for the info hash and for checking every piece.
 */
#ifndef BITTORRENT_SHA1_H
#define BITTORRENT_SHA1_H

#include <stddef.h>

#define SHA1_LENGTH 20

void sha1(const void *data, size_t length, unsigned char digest[SHA1_LENGTH]);

#endif
