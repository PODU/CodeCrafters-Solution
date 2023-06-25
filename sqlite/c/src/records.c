#include "records.h"

#include <stdlib.h>
#include <string.h>

#include "cursor.h"
#include "util.h"

static size_t put_utf8(unsigned char *out, uint32_t code_point) {
    if (code_point < 0x80) {
        out[0] = (unsigned char) code_point;
        return 1;
    }
    if (code_point < 0x800) {
        out[0] = (unsigned char) (0xC0 | code_point >> 6);
        out[1] = (unsigned char) (0x80 | (code_point & 0x3F));
        return 2;
    }
    if (code_point < 0x10000) {
        out[0] = (unsigned char) (0xE0 | code_point >> 12);
        out[1] = (unsigned char) (0x80 | (code_point >> 6 & 0x3F));
        out[2] = (unsigned char) (0x80 | (code_point & 0x3F));
        return 3;
    }
    out[0] = (unsigned char) (0xF0 | code_point >> 18);
    out[1] = (unsigned char) (0x80 | (code_point >> 12 & 0x3F));
    out[2] = (unsigned char) (0x80 | (code_point >> 6 & 0x3F));
    out[3] = (unsigned char) (0x80 | (code_point & 0x3F));
    return 4;
}

/**
 * Writes UTF-16 text out as UTF-8, and returns how many bytes that took. A
 * broken surrogate pair or a stray last byte becomes U+FFFD, as in Java.
 */
static size_t utf16_to_utf8(const unsigned char *in, size_t length, bool big_endian, unsigned char *out) {
    size_t written = 0;
    size_t i = 0;
    while (i + 1 < length) {
        uint32_t unit = big_endian ? (uint32_t) in[i] << 8 | in[i + 1] : (uint32_t) in[i + 1] << 8 | in[i];
        i += 2;
        if (unit >= 0xD800 && unit < 0xDC00 && i + 1 < length) {
            uint32_t low = big_endian ? (uint32_t) in[i] << 8 | in[i + 1] : (uint32_t) in[i + 1] << 8 | in[i];
            if (low >= 0xDC00 && low < 0xE000) {
                i += 2;
                written += put_utf8(out + written, 0x10000 + ((unit - 0xD800) << 10) + (low - 0xDC00));
                continue;
            }
        }
        if (unit >= 0xD800 && unit < 0xE000) {
            unit = 0xFFFD;
        }
        written += put_utf8(out + written, unit);
    }
    if (i < length) {
        written += put_utf8(out + written, 0xFFFD);
    }
    return written;
}

static Value read_value(Cursor *body, int64_t serial_type, TextEncoding encoding, Record *record,
                        size_t payload_size, size_t *text_used) {
    switch (serial_type < 12 ? serial_type : 12) {
    case 0:
        return value_null();
    case 1:
        return value_integer(cursor_signed(body, 1));
    case 2:
        return value_integer(cursor_signed(body, 2));
    case 3:
        return value_integer(cursor_signed(body, 3));
    case 4:
        return value_integer(cursor_signed(body, 4));
    case 5:
        return value_integer(cursor_signed(body, 6));
    case 6:
        return value_integer(cursor_signed(body, 8));
    case 7: {
        int64_t bits = cursor_signed(body, 8);
        double real;
        memcpy(&real, &bits, sizeof real);
        return value_real(real);
    }
    case 8:
        return value_integer(0); // the constants 0 and 1 take no space in the body at all
    case 9:
        return value_integer(1);
    case 10:
    case 11:
        fail("reserved serial type %d", (int) serial_type);
    default:
        break;
    }

    // From 12 up: even numbers are blobs, odd numbers are text.
    if (serial_type < 0) {
        fail("database disk image is malformed");
    }
    Value value = { .type = serial_type % 2 == 0 ? VALUE_BLOB : VALUE_TEXT };
    value.length = (size_t) ((serial_type - (serial_type % 2 == 0 ? 12 : 13)) / 2);
    value.bytes = cursor_take(body, value.length);
    if (value.type == VALUE_TEXT && encoding != TEXT_UTF8) {
        // UTF-8 never takes more than twice the bytes of UTF-16, plus 3 for a stray last byte.
        if (record->text == NULL) {
            record->text = xmalloc(2 * payload_size + 4);
        }
        unsigned char *out = record->text + *text_used;
        value.length = utf16_to_utf8(value.bytes, value.length, encoding == TEXT_UTF16BE, out);
        value.bytes = out;
        *text_used += value.length;
    }
    return value;
}

Record record_decode(const unsigned char *payload, size_t size, TextEncoding encoding) {
    Record record = { 0 };
    size_t capacity = 0;
    Cursor header = cursor_at(payload, size, 0);
    int64_t header_size = cursor_varint(&header); // this count includes the varint itself
    if (header_size < 0 || (uint64_t) header_size > size) {
        fail("database disk image is malformed");
    }

    Cursor body = cursor_at(payload, size, (size_t) header_size);
    size_t text_used = 0;
    while (header.position < (size_t) header_size) {
        int64_t serial_type = cursor_varint(&header);
        record.values = grow(record.values, record.count, &capacity, sizeof *record.values);
        record.values[record.count++] = read_value(&body, serial_type, encoding, &record, size, &text_used);
    }
    return record;
}

void record_free(Record *record) {
    free(record->values);
    free(record->text);
    *record = (Record) { 0 };
}
