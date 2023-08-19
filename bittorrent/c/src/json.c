#include "json.h"

/**
 * How many bytes from `bytes` make one valid UTF-8 character, or 0 if they
 * don't. On 0, `*bad_length` says how many bytes to swap for one U+FFFD (the
 * "maximal subpart" rule, which Java's decoder follows too).
 */
static size_t utf8_sequence(const unsigned char *bytes, size_t available, size_t *bad_length, unsigned *code_point) {
    unsigned char lead = bytes[0];
    if (lead < 0x80) {
        *code_point = lead;
        return 1;
    }

    size_t needed;
    unsigned char low = 0x80, high = 0xBF; // allowed range for the second byte
    unsigned value;
    if (lead >= 0xC2 && lead <= 0xDF) {
        needed = 2;
        value = lead & 0x1F;
    } else if (lead >= 0xE0 && lead <= 0xEF) {
        needed = 3;
        value = lead & 0x0F;
        if (lead == 0xE0) {
            low = 0xA0; // no overlong forms
        } else if (lead == 0xED) {
            high = 0x9F; // no surrogates
        }
    } else if (lead >= 0xF0 && lead <= 0xF4) {
        needed = 4;
        value = lead & 0x07;
        if (lead == 0xF0) {
            low = 0x90;
        } else if (lead == 0xF4) {
            high = 0x8F; // nothing past U+10FFFF
        }
    } else {
        *bad_length = 1;
        return 0;
    }

    for (size_t i = 1; i < needed; i++) {
        unsigned char lowest = i == 1 ? low : 0x80;
        unsigned char highest = i == 1 ? high : 0xBF;
        if (i >= available || bytes[i] < lowest || bytes[i] > highest) {
            *bad_length = i;
            return 0;
        }
        value = (value << 6) | (bytes[i] & 0x3F);
    }
    *code_point = value;
    return needed;
}

/** Writes bytes as a JSON string: decoded as UTF-8, escaped the way Gson escapes. */
static void write_string(const unsigned char *bytes, size_t length, Buffer *out) {
    static const unsigned char replacement[] = { 0xEF, 0xBF, 0xBD }; // U+FFFD
    buffer_append_byte(out, '"');
    size_t i = 0;
    while (i < length) {
        size_t bad_length = 0;
        unsigned code_point = 0;
        size_t size = utf8_sequence(bytes + i, length - i, &bad_length, &code_point);
        if (size == 0) {
            buffer_append(out, replacement, sizeof replacement);
            i += bad_length;
            continue;
        }
        switch (code_point) {
        case '"': buffer_append_text(out, "\\\""); break;
        case '\\': buffer_append_text(out, "\\\\"); break;
        case '\t': buffer_append_text(out, "\\t"); break;
        case '\b': buffer_append_text(out, "\\b"); break;
        case '\n': buffer_append_text(out, "\\n"); break;
        case '\r': buffer_append_text(out, "\\r"); break;
        case '\f': buffer_append_text(out, "\\f"); break;
        case 0x2028: buffer_append_text(out, "\\u2028"); break;
        case 0x2029: buffer_append_text(out, "\\u2029"); break;
        default:
            if (code_point < 0x20) {
                buffer_printf(out, "\\u%04x", code_point);
            } else {
                buffer_append(out, bytes + i, size);
            }
        }
        i += size;
    }
    buffer_append_byte(out, '"');
}

void json_write(const Bencode *value, Buffer *out) {
    switch (value->type) {
    case BENCODE_STRING:
        write_string(value->bytes, value->length, out);
        break;
    case BENCODE_INTEGER:
        buffer_printf(out, "%lld", value->integer);
        break;
    case BENCODE_LIST:
        buffer_append_byte(out, '[');
        for (size_t i = 0; i < value->item_count; i++) {
            if (i > 0) {
                buffer_append_byte(out, ',');
            }
            json_write(value->items[i], out);
        }
        buffer_append_byte(out, ']');
        break;
    case BENCODE_DICTIONARY:
        buffer_append_byte(out, '{');
        for (size_t i = 0; i < value->entry_count; i++) {
            if (i > 0) {
                buffer_append_byte(out, ',');
            }
            write_string(value->entries[i].key, value->entries[i].key_length, out);
            buffer_append_byte(out, ':');
            json_write(value->entries[i].value, out);
        }
        buffer_append_byte(out, '}');
        break;
    }
}
