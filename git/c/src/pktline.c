#include "pktline.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

int pkt_has_more(const PktReader *reader) {
    return reader->position + 4 <= reader->len;
}

int pkt_next(PktReader *reader, const unsigned char **line, size_t *line_len) {
    char digits[5];
    memcpy(digits, reader->data + reader->position, 4);
    digits[4] = '\0';
    char *end;
    unsigned long length = strtoul(digits, &end, 16);
    if (*end != '\0') die("malformed pkt-line at byte %lu", (unsigned long)reader->position);
    if (length == 0) {
        reader->position += 4;
        return 0;
    }
    if (length < 4 || reader->position + length > reader->len) {
        die("malformed pkt-line at byte %lu", (unsigned long)reader->position);
    }
    *line = reader->data + reader->position + 4;
    *line_len = length - 4;
    reader->position += length;
    return 1;
}

void pkt_write(Buf *out, const char *line) {
    buf_printf(out, "%04x%s", (unsigned)(strlen(line) + 4), line);
}

void pkt_flush(Buf *out) {
    buf_append_str(out, "0000");
}
