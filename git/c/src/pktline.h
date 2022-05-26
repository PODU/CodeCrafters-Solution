#ifndef PKTLINE_H
#define PKTLINE_H

#include <stddef.h>

#include "util.h"

/*
 * Git's pkt-line framing: four hex digits giving the length (including those
 * four digits), then the data. "0000" is a flush packet that marks the end of
 * a section, and it carries no data.
 */
typedef struct {
    const unsigned char *data;
    size_t len;
    size_t position;
} PktReader;

int pkt_has_more(const PktReader *reader);

/* Reads the next line. Returns 1 with `line`/`line_len` set, or 0 for a flush packet. */
int pkt_next(PktReader *reader, const unsigned char **line, size_t *line_len);

void pkt_write(Buf *out, const char *line);
void pkt_flush(Buf *out);

#endif
