/*
 * Turns a decoded bencode value into JSON for the `decode` command, in the
 * same compact form the Java version printed with Gson: byte strings are read
 * as UTF-8, and dictionary keys come out in their sorted order.
 */
#ifndef BITTORRENT_JSON_H
#define BITTORRENT_JSON_H

#include "bencode.h"
#include "util.h"

void json_write(const Bencode *value, Buffer *out);

#endif
