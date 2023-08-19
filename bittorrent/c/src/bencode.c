#include "bencode.h"

#include <stdlib.h>
#include <string.h>

/* Deep enough for any real torrent, shallow enough that hostile input can't blow the stack. */
#define MAX_DEPTH 512

typedef struct {
    const unsigned char *data;
    size_t length;
    size_t position;
} Decoder;

static Bencode *new_value(BencodeType type) {
    Bencode *value = xcalloc(1, sizeof *value);
    value->type = type;
    return value;
}

Bencode *bencode_new_string(const void *bytes, size_t length) {
    Bencode *value = new_value(BENCODE_STRING);
    value->bytes = xmalloc(length + 1);
    if (length > 0) {
        memcpy(value->bytes, bytes, length);
    }
    value->bytes[length] = '\0';
    value->length = length;
    return value;
}

Bencode *bencode_new_integer(long long number) {
    Bencode *value = new_value(BENCODE_INTEGER);
    value->integer = number;
    return value;
}

Bencode *bencode_new_list(void) {
    return new_value(BENCODE_LIST);
}

Bencode *bencode_new_dictionary(void) {
    return new_value(BENCODE_DICTIONARY);
}

void bencode_list_add(Bencode *list, Bencode *item) {
    if (list->item_count == list->item_capacity) {
        list->item_capacity = list->item_capacity == 0 ? 4 : list->item_capacity * 2;
        list->items = xrealloc(list->items, list->item_capacity * sizeof *list->items);
    }
    list->items[list->item_count++] = item;
}

/** Byte order, shorter first on a tie: the order bencode wants keys in. */
static int compare_keys(const unsigned char *a, size_t a_length, const unsigned char *b, size_t b_length) {
    size_t shorter = a_length < b_length ? a_length : b_length;
    int result = shorter == 0 ? 0 : memcmp(a, b, shorter);
    if (result != 0) {
        return result;
    }
    return a_length < b_length ? -1 : a_length > b_length ? 1 : 0;
}

void bencode_put(Bencode *dictionary, const void *key, size_t key_length, Bencode *value) {
    size_t low = 0, high = dictionary->entry_count;
    while (low < high) {
        size_t middle = low + (high - low) / 2;
        BencodeEntry *entry = &dictionary->entries[middle];
        int order = compare_keys(entry->key, entry->key_length, key, key_length);
        if (order == 0) {
            bencode_free(entry->value); // a repeated key: the last one wins, as with a map
            entry->value = value;
            return;
        }
        if (order < 0) {
            low = middle + 1;
        } else {
            high = middle;
        }
    }
    if (dictionary->entry_count == dictionary->entry_capacity) {
        dictionary->entry_capacity = dictionary->entry_capacity == 0 ? 4 : dictionary->entry_capacity * 2;
        dictionary->entries = xrealloc(dictionary->entries, dictionary->entry_capacity * sizeof *dictionary->entries);
    }
    memmove(&dictionary->entries[low + 1], &dictionary->entries[low],
            (dictionary->entry_count - low) * sizeof *dictionary->entries);
    BencodeEntry *entry = &dictionary->entries[low];
    entry->key = xmalloc(key_length + 1);
    if (key_length > 0) {
        memcpy(entry->key, key, key_length);
    }
    entry->key[key_length] = '\0';
    entry->key_length = key_length;
    entry->value = value;
    dictionary->entry_count++;
}

void bencode_free(Bencode *value) {
    if (value == NULL) {
        return;
    }
    free(value->bytes);
    for (size_t i = 0; i < value->item_count; i++) {
        bencode_free(value->items[i]);
    }
    free(value->items);
    for (size_t i = 0; i < value->entry_count; i++) {
        free(value->entries[i].key);
        bencode_free(value->entries[i].value);
    }
    free(value->entries);
    free(value);
}

const Bencode *bencode_get(const Bencode *dictionary, const char *key) {
    if (dictionary == NULL || dictionary->type != BENCODE_DICTIONARY) {
        return NULL;
    }
    size_t key_length = strlen(key);
    for (size_t i = 0; i < dictionary->entry_count; i++) {
        const BencodeEntry *entry = &dictionary->entries[i];
        if (compare_keys(entry->key, entry->key_length, (const unsigned char *) key, key_length) == 0) {
            return entry->value;
        }
    }
    return NULL;
}

const Bencode *bencode_get_typed(const Bencode *dictionary, const char *key, BencodeType type) {
    const Bencode *value = bencode_get(dictionary, key);
    return value != NULL && value->type == type ? value : NULL;
}

/* Consumes through the terminator. Returns the text's start offset, or SIZE_MAX if we hit the end first. */
static size_t read_until(Decoder *decoder, unsigned char terminator, size_t *text_length) {
    size_t start = decoder->position;
    while (decoder->position < decoder->length && decoder->data[decoder->position] != terminator) {
        decoder->position++;
    }
    if (decoder->position >= decoder->length) {
        set_error("unexpected end of bencoded data");
        return SIZE_MAX;
    }
    *text_length = decoder->position++ - start;
    return start;
}

static bool read_number(Decoder *decoder, unsigned char terminator, long long *number) {
    size_t length;
    size_t start = read_until(decoder, terminator, &length);
    if (start == SIZE_MAX) {
        return false;
    }
    const char *text = (const char *) decoder->data + start;
    if (!parse_long(text, length, number)) {
        set_error("For input string: \"%.*s\"", (int) length, text);
        return false;
    }
    return true;
}

static Bencode *next(Decoder *decoder, int depth) {
    if (decoder->position >= decoder->length) {
        set_error("unexpected end of bencoded data");
        return NULL;
    }
    if (depth > MAX_DEPTH) {
        set_error("bencoded data is nested too deeply");
        return NULL;
    }
    unsigned char type = decoder->data[decoder->position];

    if (type == 'i') {
        decoder->position++;
        long long number;
        return read_number(decoder, 'e', &number) ? bencode_new_integer(number) : NULL;
    }

    if (type == 'l') {
        decoder->position++;
        Bencode *list = bencode_new_list();
        while (decoder->position < decoder->length && decoder->data[decoder->position] != 'e') {
            Bencode *item = next(decoder, depth + 1);
            if (item == NULL) {
                bencode_free(list);
                return NULL;
            }
            bencode_list_add(list, item);
        }
        if (decoder->position >= decoder->length) {
            set_error("unexpected end of bencoded data");
            bencode_free(list);
            return NULL;
        }
        decoder->position++;
        return list;
    }

    if (type == 'd') {
        decoder->position++;
        Bencode *dictionary = bencode_new_dictionary();
        while (decoder->position < decoder->length && decoder->data[decoder->position] != 'e') {
            Bencode *key = next(decoder, depth + 1);
            if (key == NULL || key->type != BENCODE_STRING) {
                if (key != NULL) {
                    set_error("dictionary key at byte %zu isn't a string", decoder->position);
                }
                bencode_free(key);
                bencode_free(dictionary);
                return NULL;
            }
            Bencode *value = next(decoder, depth + 1);
            if (value == NULL) {
                bencode_free(key);
                bencode_free(dictionary);
                return NULL;
            }
            bencode_put(dictionary, key->bytes, key->length, value);
            bencode_free(key);
        }
        if (decoder->position >= decoder->length) {
            set_error("unexpected end of bencoded data");
            bencode_free(dictionary);
            return NULL;
        }
        decoder->position++;
        return dictionary;
    }

    if (type >= '0' && type <= '9') {
        long long length;
        if (!read_number(decoder, ':', &length)) {
            return NULL;
        }
        if (length < 0 || (unsigned long long) length > decoder->length - decoder->position) {
            set_error("string runs past the end of the data");
            return NULL;
        }
        Bencode *string = bencode_new_string(decoder->data + decoder->position, (size_t) length);
        decoder->position += (size_t) length;
        return string;
    }

    set_error("unexpected byte '%c' at position %zu", type, decoder->position);
    return NULL;
}

Bencode *bencode_decode(const unsigned char *data, size_t length) {
    Decoder decoder = { data, length, 0 };
    Bencode *value = next(&decoder, 0);
    if (value != NULL && decoder.position != length) {
        set_error("trailing data after bencoded value at byte %zu", decoder.position);
        bencode_free(value);
        return NULL;
    }
    return value;
}

Bencode *bencode_decode_prefix(const unsigned char *data, size_t length, size_t *end) {
    Decoder decoder = { data, length, 0 };
    Bencode *value = next(&decoder, 0);
    *end = decoder.position;
    return value;
}

void bencode_encode(const Bencode *value, Buffer *out) {
    switch (value->type) {
    case BENCODE_STRING:
        buffer_printf(out, "%zu:", value->length);
        buffer_append(out, value->bytes, value->length);
        break;
    case BENCODE_INTEGER:
        buffer_printf(out, "i%llde", value->integer);
        break;
    case BENCODE_LIST:
        buffer_append_byte(out, 'l');
        for (size_t i = 0; i < value->item_count; i++) {
            bencode_encode(value->items[i], out);
        }
        buffer_append_byte(out, 'e');
        break;
    case BENCODE_DICTIONARY:
        // Bencode wants keys in byte order, which is the order the entries are already kept in.
        buffer_append_byte(out, 'd');
        for (size_t i = 0; i < value->entry_count; i++) {
            buffer_printf(out, "%zu:", value->entries[i].key_length);
            buffer_append(out, value->entries[i].key, value->entries[i].key_length);
            bencode_encode(value->entries[i].value, out);
        }
        buffer_append_byte(out, 'e');
        break;
    }
}
