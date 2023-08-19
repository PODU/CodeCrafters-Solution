/* A magnet link: magnet:?xt=urn:btih:<hex info hash>&dn=<name>&tr=<tracker url> */
#ifndef BITTORRENT_MAGNET_H
#define BITTORRENT_MAGNET_H

#include <stdbool.h>

#include "sha1.h"

typedef struct {
    unsigned char info_hash[SHA1_LENGTH];
    char *name;         /* NULL if the link has none */
    char *tracker_url;  /* the first tr= only, or NULL */
} Magnet;

bool magnet_parse(const char *link, Magnet *magnet);
void magnet_free(Magnet *magnet);

#endif
