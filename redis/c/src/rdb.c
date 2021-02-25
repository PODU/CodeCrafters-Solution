/*
 * Reads RDB snapshots. Only string values are supported, which covers the
 * challenge. The file layout is described at https://rdb.fnordig.de/file_format.html
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

#include "commands.h"

#define OP_METADATA 0xFA
#define OP_RESIZE_DB 0xFB
#define OP_EXPIRE_MILLIS 0xFC
#define OP_EXPIRE_SECONDS 0xFD
#define OP_SELECT_DB 0xFE
#define OP_END 0xFF
#define TYPE_STRING 0x00

typedef struct {
    const unsigned char *data;
    size_t len;
    size_t pos;
} Parser;

static bool take(Parser *p, size_t n, const unsigned char **out) {
    if (p->len - p->pos < n) {
        return false;
    }
    *out = p->data + p->pos;
    p->pos += n;
    return true;
}

static bool read_byte(Parser *p, unsigned *out) {
    const unsigned char *b;
    if (!take(p, 1, &b)) {
        return false;
    }
    *out = b[0];
    return true;
}

static uint64_t little_endian(const unsigned char *b, int n) {
    uint64_t value = 0;
    for (int i = n - 1; i >= 0; i--) {
        value = (value << 8) | b[i];
    }
    return value;
}

/*
 * The top two bits of the first byte say how the length is stored: 6 bits,
 * 14 bits, or a full 4 bytes (big endian). 0b11 means it's not a length at
 * all but one of the special string encodings, which read_string deals with.
 */
static bool read_length(Parser *p, size_t *out) {
    unsigned first;
    if (!read_byte(p, &first)) {
        return false;
    }
    const unsigned char *b;
    switch (first >> 6) {
    case 0:
        *out = first & 0x3F;
        return true;
    case 1: {
        unsigned second;
        if (!read_byte(p, &second)) {
            return false;
        }
        *out = ((size_t)(first & 0x3F) << 8) | second;
        return true;
    }
    case 2:
        if (!take(p, 4, &b)) {
            return false;
        }
        *out = (size_t)b[0] << 24 | (size_t)b[1] << 16 | (size_t)b[2] << 8 | b[3];
        return true;
    default:
        return false;
    }
}

static bool read_string(Parser *p, Str *out) {
    if (p->pos >= p->len) {
        return false;
    }
    unsigned first = p->data[p->pos];
    if (first >> 6 == 3) {
        p->pos++;
        // Small numbers are stored as little-endian integers rather than text.
        const unsigned char *b;
        long long number;
        switch (first & 0x3F) {
        case 0:
            if (!take(p, 1, &b)) {
                return false;
            }
            number = (int8_t)b[0];
            break;
        case 1:
            if (!take(p, 2, &b)) {
                return false;
            }
            number = (int16_t)(uint16_t)little_endian(b, 2);
            break;
        case 2:
            if (!take(p, 4, &b)) {
                return false;
            }
            number = (int32_t)(uint32_t)little_endian(b, 4);
            break;
        default:
            return false; // LZF-compressed strings aren't supported
        }
        char text[32];
        int n = snprintf(text, sizeof text, "%lld", number);
        *out = str_dup(text, (size_t)n);
        return true;
    }
    size_t length;
    const unsigned char *bytes;
    if (!read_length(p, &length) || !take(p, length, &bytes)) {
        return false;
    }
    *out = str_dup((const char *)bytes, length);
    return true;
}

int rdb_load_bytes(const unsigned char *data, size_t len) {
    Parser p = {data, len, 0};
    const unsigned char *header;
    if (!take(&p, 9, &header) || memcmp(header, "REDIS", 5) != 0) {
        return -1; // not an RDB file
    }

    bool has_expiry = false;
    int64_t expires_at = 0;
    while (p.pos < p.len) {
        unsigned opcode;
        read_byte(&p, &opcode);
        const unsigned char *b;
        size_t ignored;
        Str name, value;
        switch (opcode) {
        case OP_METADATA:
            if (!read_string(&p, &name)) {
                return -1;
            }
            str_free(&name);
            if (!read_string(&p, &value)) {
                return -1;
            }
            str_free(&value);
            break;
        case OP_SELECT_DB:
            if (!read_length(&p, &ignored)) {
                return -1;
            }
            break;
        case OP_RESIZE_DB:
            if (!read_length(&p, &ignored) || !read_length(&p, &ignored)) {
                return -1;
            }
            break;
        case OP_EXPIRE_SECONDS:
            if (!take(&p, 4, &b)) {
                return -1;
            }
            has_expiry = true;
            expires_at = (int64_t)little_endian(b, 4) * 1000;
            break;
        case OP_EXPIRE_MILLIS:
            if (!take(&p, 8, &b)) {
                return -1;
            }
            has_expiry = true;
            expires_at = (int64_t)little_endian(b, 8);
            break;
        case OP_END:
            return 0; // a checksum follows, which we don't bother checking
        case TYPE_STRING:
            if (!read_string(&p, &name)) {
                return -1;
            }
            if (!read_string(&p, &value)) {
                str_free(&name);
                return -1;
            }
            if (!has_expiry || expires_at > now_ms()) {
                db_put_string(&name, value);
                db_set_expiry(&name, has_expiry, expires_at);
            } else {
                str_free(&value);
            }
            str_free(&name);
            has_expiry = false;
            break;
        default:
            return -1; // an unsupported value type
        }
    }
    return 0;
}

/* A missing file just means we start out empty. */
int rdb_load_file(const char *path) {
    struct stat st;
    if (stat(path, &st) != 0 || !S_ISREG(st.st_mode)) {
        return 0;
    }
    FILE *f = fopen(path, "rb");
    if (f == NULL) {
        return -1;
    }
    size_t size = (size_t)st.st_size;
    unsigned char *data = xmalloc(size + 1);
    size_t got = fread(data, 1, size, f);
    fclose(f);
    int rc = rdb_load_bytes(data, got);
    free(data);
    return rc;
}
