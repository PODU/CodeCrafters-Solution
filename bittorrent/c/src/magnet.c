#include "magnet.h"

#include <stdlib.h>
#include <string.h>

#include "util.h"

#define PREFIX "magnet:?"
#define HASH_PREFIX "urn:btih:"

static int hex_digit(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

/** Form-style URL decoding, like Java's URLDecoder: %XX is a byte and + is a space. NULL if malformed. */
static char *url_decode(const char *text, size_t length) {
    char *decoded = xmalloc(length + 1);
    size_t out = 0;
    for (size_t i = 0; i < length; i++) {
        if (text[i] == '+') {
            decoded[out++] = ' ';
        } else if (text[i] == '%') {
            int high = i + 2 < length ? hex_digit(text[i + 1]) : -1;
            int low = i + 2 < length ? hex_digit(text[i + 2]) : -1;
            if (high < 0 || low < 0) {
                set_error("illegal %% escape in magnet link");
                free(decoded);
                return NULL;
            }
            decoded[out++] = (char) (high * 16 + low);
            i += 2;
        } else {
            decoded[out++] = text[i];
        }
    }
    decoded[out] = '\0';
    return decoded;
}

bool magnet_parse(const char *link, Magnet *magnet) {
    *magnet = (Magnet) { 0 };
    if (strncmp(link, PREFIX, strlen(PREFIX)) != 0) {
        set_error("not a magnet link: %s", link);
        return false;
    }

    bool have_hash = false;
    const char *parameter = link + strlen(PREFIX);
    while (*parameter != '\0') {
        const char *end = strchr(parameter, '&');
        size_t length = end == NULL ? strlen(parameter) : (size_t) (end - parameter);
        const char *equals = memchr(parameter, '=', length);
        if (equals != NULL) {
            size_t key_length = (size_t) (equals - parameter);
            char *value = url_decode(equals + 1, length - key_length - 1);
            if (value == NULL) {
                magnet_free(magnet);
                return false;
            }
            if (key_length == 2 && strncmp(parameter, "xt", 2) == 0) {
                if (strncmp(value, HASH_PREFIX, strlen(HASH_PREFIX)) == 0) {
                    const char *hex = value + strlen(HASH_PREFIX);
                    if (strlen(hex) != 2 * SHA1_LENGTH) {
                        set_error("info hash in magnet link should be %d hex digits", 2 * SHA1_LENGTH);
                        free(value);
                        magnet_free(magnet);
                        return false;
                    }
                    for (int i = 0; i < SHA1_LENGTH; i++) {
                        int high = hex_digit(hex[2 * i]), low = hex_digit(hex[2 * i + 1]);
                        if (high < 0 || low < 0) {
                            set_error("info hash in magnet link isn't hex: %s", hex);
                            free(value);
                            magnet_free(magnet);
                            return false;
                        }
                        magnet->info_hash[i] = (unsigned char) (high * 16 + low);
                    }
                    have_hash = true;
                }
                free(value);
            } else if (key_length == 2 && strncmp(parameter, "dn", 2) == 0) {
                free(magnet->name);
                magnet->name = value;
            } else if (key_length == 2 && strncmp(parameter, "tr", 2) == 0 && magnet->tracker_url == NULL) {
                magnet->tracker_url = value; // we only use the first tracker
            } else {
                free(value);
            }
        }
        parameter += length;
        if (*parameter == '&') {
            parameter++;
        }
    }

    if (!have_hash) {
        set_error("magnet link has no xt=urn:btih: info hash");
        magnet_free(magnet);
        return false;
    }
    return true;
}

void magnet_free(Magnet *magnet) {
    free(magnet->name);
    free(magnet->tracker_url);
    *magnet = (Magnet) { 0 };
}
