/*
 * Bitmaps aren't a type of their own. They're ordinary strings read and written
 * one bit at a time, and bit 0 is the highest bit of the first byte.
 */
#include <limits.h>
#include <stdlib.h>
#include <string.h>

#include "commands.h"

/* Real Redis stops at 512MB strings, which is 2^32 bits. */
#define MAX_OFFSET ((1LL << 32) - 1)

static bool parse_offset(const Str *text, long long *offset) {
    return parse_ll(text->p, text->len, offset) && *offset >= 0 && *offset <= MAX_OFFSET;
}

Status cmd_setbit(Client *c, Cmd *cmd, Buf *out) {
    (void)c;
    if (cmd->argc < 4) {
        return ST_ARGS;
    }
    const Str *key = &cmd->argv[1];
    long long offset;
    if (!parse_offset(&cmd->argv[2], &offset)) {
        resp_error(out, "ERR bit offset is not an integer or out of range");
        return ST_OK;
    }
    const Str *bit = &cmd->argv[3];
    if (!str_eq(bit, "0") && !str_eq(bit, "1")) {
        resp_error(out, "ERR bit is not an integer or out of range");
        return ST_OK;
    }

    LOOKUP(v, key, VT_STRING);
    if (v == NULL) {
        v = db_put(key, VT_STRING);
    }
    size_t index = (size_t)(offset >> 3);
    if (index >= v->str.len) {
        // New bytes come in as zeros.
        v->str.p = xrealloc(v->str.p, index + 2);
        memset(v->str.p + v->str.len, 0, index + 2 - v->str.len);
        v->str.len = index + 1;
    }
    unsigned char mask = (unsigned char)(0x80u >> (offset & 7));
    unsigned char *byte = (unsigned char *)&v->str.p[index];
    int previous = (*byte & mask) != 0;
    if (str_eq(bit, "1")) {
        *byte |= mask;
    } else {
        *byte &= (unsigned char)~mask;
    }
    db_touch(key);
    resp_int(out, previous);
    return ST_OK;
}

Status cmd_getbit(Client *c, Cmd *cmd, Buf *out) {
    (void)c;
    if (cmd->argc < 3) {
        return ST_ARGS;
    }
    LOOKUP(v, &cmd->argv[1], VT_STRING);
    long long offset;
    if (!parse_offset(&cmd->argv[2], &offset)) {
        resp_error(out, "ERR bit offset is not an integer or out of range");
        return ST_OK;
    }
    size_t index = (size_t)(offset >> 3);
    if (v == NULL || index >= v->str.len) {
        resp_int(out, 0);
        return ST_OK;
    }
    unsigned char byte = (unsigned char)v->str.p[index];
    resp_int(out, (byte & (0x80u >> (offset & 7))) != 0);
    return ST_OK;
}

Status cmd_strlen(Client *c, Cmd *cmd, Buf *out) {
    (void)c;
    if (cmd->argc < 2) {
        return ST_ARGS;
    }
    LOOKUP(v, &cmd->argv[1], VT_STRING);
    resp_int(out, v == NULL ? 0 : (long long)v->str.len);
    return ST_OK;
}

/* Byte positions, inclusive, and negative ones count back from the end. */
static long long clamp(long long index, long long length) {
    if (index < 0) {
        index += length;
    }
    if (index > INT_MAX) {
        index = INT_MAX;
    }
    return index < 0 ? 0 : index;
}

Status cmd_bitcount(Client *c, Cmd *cmd, Buf *out) {
    (void)c;
    if (cmd->argc < 2) {
        return ST_ARGS;
    }
    LOOKUP(v, &cmd->argv[1], VT_STRING);
    const unsigned char *bytes = v == NULL ? NULL : (const unsigned char *)v->str.p;
    long long length = v == NULL ? 0 : (long long)v->str.len;
    long long start = 0;
    long long end = length - 1;
    if (cmd->argc >= 4) {
        long long first, last;
        if (!parse_ll(cmd->argv[2].p, cmd->argv[2].len, &first) ||
            !parse_ll(cmd->argv[3].p, cmd->argv[3].len, &last)) {
            return ST_NOT_INT;
        }
        start = clamp(first, length);
        end = clamp(last, length);
        if (end > length - 1) {
            end = length - 1;
        }
    }
    long long count = 0;
    for (long long i = start; i <= end; i++) {
        count += __builtin_popcount(bytes[i]);
    }
    resp_int(out, count);
    return ST_OK;
}

Status cmd_bitop(Client *c, Cmd *cmd, Buf *out) {
    (void)c;
    if (cmd->argc < 4) {
        return ST_ARGS;
    }
    const Str *op = &cmd->argv[1];
    const Str *destination = &cmd->argv[2];
    int nsources = cmd->argc - 3;
    bool is_not = str_eq_nocase(op, "NOT");
    if (is_not && nsources != 1) {
        resp_error(out, "ERR BITOP NOT must be called with a single source key.");
        return ST_OK;
    }

    // Look every source up before touching anything: the destination may be one of them.
    const Str **inputs = xmalloc((size_t)nsources * sizeof(Str *));
    static const Str empty = {"", 0};
    size_t length = 0;
    for (int i = 0; i < nsources; i++) {
        bool wrong_type;
        Value *v = db_get_typed(&cmd->argv[3 + i], VT_STRING, &wrong_type);
        if (wrong_type) {
            free(inputs);
            return ST_WRONGTYPE;
        }
        inputs[i] = v == NULL ? &empty : &v->str;
        if (inputs[i]->len > length) {
            length = inputs[i]->len;
        }
    }

    int kind = str_eq_nocase(op, "AND") ? 1 : str_eq_nocase(op, "OR") ? 2 : str_eq_nocase(op, "XOR") ? 3 : 0;
    if (kind == 0 && nsources > 1 && length > 0) {
        free(inputs);
        resp_error(out, "ERR syntax error");
        return ST_OK;
    }

    // Shorter inputs act as if they were padded out with zero bytes.
    char *result = xmalloc(length + 1);
    for (size_t i = 0; i < length; i++) {
        unsigned combined = i < inputs[0]->len ? (unsigned char)inputs[0]->p[i] : 0;
        for (int s = 1; s < nsources; s++) {
            unsigned b = i < inputs[s]->len ? (unsigned char)inputs[s]->p[i] : 0;
            combined = kind == 1 ? (combined & b) : kind == 2 ? (combined | b) : (combined ^ b);
        }
        result[i] = (char)(unsigned char)(is_not ? ~combined : combined);
    }
    result[length] = '\0';
    free(inputs);

    if (length == 0) {
        free(result);
        db_remove(destination);
    } else {
        Str value = {result, length};
        db_put_string(destination, value);
        db_set_expiry(destination, false, 0);
    }
    resp_int(out, (long long)length);
    return ST_OK;
}
