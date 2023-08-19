#define _POSIX_C_SOURCE 200809L

#include "tracker.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>

#include "bencode.h"
#include "net.h"
#include "peer.h"
#include "util.h"

#define CONNECT_TIMEOUT_MS 10000
#define READ_TIMEOUT_MS 20000
#define MAX_REDIRECTS 5
#define MAX_RESPONSE_SIZE (16 * 1024 * 1024)

/** URL-encodes raw bytes. The info hash is binary, so it can't go into the URL as text. */
static void percent_encode(const unsigned char *bytes, size_t length, Buffer *out) {
    for (size_t i = 0; i < length; i++) {
        unsigned char c = bytes[i];
        bool unreserved = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')
                || c == '-' || c == '_' || c == '.' || c == '~';
        if (unreserved) {
            buffer_append_byte(out, c);
        } else {
            buffer_printf(out, "%%%02X", c);
        }
    }
}

// Minimal HTTP/1.1 client: one GET, Connection: close, follows redirects.

typedef struct {
    char *host;
    int port;
    char *target; /* path and query, starting with '/' */
} Url;

static void url_free(Url *url) {
    free(url->host);
    free(url->target);
    *url = (Url) { 0 };
}

static bool url_parse(const char *text, Url *url) {
    *url = (Url) { 0 };
    const char *scheme = "http://";
    if (strncasecmp(text, scheme, strlen(scheme)) != 0) {
        set_error("only http:// trackers are supported, not %s", text);
        return false;
    }
    const char *authority = text + strlen(scheme);
    size_t authority_length = strcspn(authority, "/?#");
    const char *rest = authority + authority_length;

    // The host is everything before an optional :port. IPv6 addresses come in brackets.
    const char *host_start = authority;
    size_t host_length;
    const char *after_host;
    if (*authority == '[') {
        const char *close = memchr(authority, ']', authority_length);
        if (close == NULL) {
            set_error("bad tracker URL: %s", text);
            return false;
        }
        host_start = authority + 1;
        host_length = (size_t) (close - host_start);
        after_host = close + 1;
    } else {
        const char *colon = memchr(authority, ':', authority_length);
        host_length = colon == NULL ? authority_length : (size_t) (colon - authority);
        after_host = authority + host_length;
    }
    url->port = 80;
    if (after_host < rest && *after_host == ':') {
        char *port_text = xstrndup(after_host + 1, (size_t) (rest - after_host - 1));
        bool ok = parse_int(port_text, &url->port) && url->port > 0 && url->port < 65536;
        free(port_text);
        if (!ok) {
            set_error("bad port in tracker URL: %s", text);
            return false;
        }
    }
    if (host_length == 0) {
        set_error("tracker URL has no host: %s", text);
        return false;
    }
    url->host = xstrndup(host_start, host_length);

    size_t target_length = strcspn(rest, "#"); // the fragment never goes to the server
    if (target_length == 0 || rest[0] != '/') {
        Buffer target = { 0 };
        buffer_append_byte(&target, '/');
        buffer_append(&target, rest, target_length);
        buffer_append_byte(&target, '\0');
        url->target = (char *) target.data;
    } else {
        url->target = xstrndup(rest, target_length);
    }
    return true;
}

/** Finds a header's value (case-insensitively) in the header block. Returns a fresh string or NULL. */
static char *find_header(const char *headers, const char *name) {
    size_t name_length = strlen(name);
    const char *line = strstr(headers, "\r\n"); // skip the status line
    while (line != NULL && line[2] != '\0') {
        line += 2;
        const char *end = strstr(line, "\r\n");
        size_t line_length = end == NULL ? strlen(line) : (size_t) (end - line);
        if (line_length > name_length && line[name_length] == ':' && strncasecmp(line, name, name_length) == 0) {
            const char *value = line + name_length + 1;
            const char *value_end = line + line_length;
            while (value < value_end && (*value == ' ' || *value == '\t')) value++;
            while (value_end > value && (value_end[-1] == ' ' || value_end[-1] == '\t')) value_end--;
            return xstrndup(value, (size_t) (value_end - value));
        }
        line = end;
    }
    return NULL;
}

/** Undoes Transfer-Encoding: chunked. */
static bool dechunk(const unsigned char *data, size_t length, Buffer *body) {
    size_t position = 0;
    while (true) {
        size_t line_end = position;
        while (line_end + 1 < length && !(data[line_end] == '\r' && data[line_end + 1] == '\n')) {
            line_end++;
        }
        if (line_end + 1 >= length) {
            set_error("tracker sent a truncated chunked response");
            return false;
        }
        char size_text[32] = { 0 };
        size_t text_length = line_end - position < sizeof size_text - 1 ? line_end - position : sizeof size_text - 1;
        memcpy(size_text, data + position, text_length);
        char *parsed_end;
        unsigned long size = strtoul(size_text, &parsed_end, 16);
        if (parsed_end == size_text) {
            set_error("tracker sent a bad chunk size");
            return false;
        }
        position = line_end + 2;
        if (size == 0) {
            return true;
        }
        if (size > length - position) {
            set_error("tracker sent a truncated chunked response");
            return false;
        }
        buffer_append(body, data + position, size);
        position += size + 2; // the chunk, then its CRLF
        if (position > length) {
            set_error("tracker sent a truncated chunked response");
            return false;
        }
    }
}

/** GETs a URL, following redirects. Gives back the status code and body. */
static bool http_get(const char *start_url, int *status, Buffer *body) {
    char *current = xstrdup(start_url);
    for (int redirects = 0; ; redirects++) {
        Url url;
        if (!url_parse(current, &url)) {
            free(current);
            return false;
        }
        int fd = net_connect(url.host, url.port, CONNECT_TIMEOUT_MS, READ_TIMEOUT_MS);
        if (fd < 0) {
            url_free(&url);
            free(current);
            return false;
        }

        Buffer request = { 0 };
        bool ipv6 = strchr(url.host, ':') != NULL;
        buffer_printf(&request, "GET %s HTTP/1.1\r\nHost: %s%s%s", url.target,
                      ipv6 ? "[" : "", url.host, ipv6 ? "]" : "");
        if (url.port != 80) {
            buffer_printf(&request, ":%d", url.port);
        }
        buffer_append_text(&request, "\r\nUser-Agent: codecrafters-bittorrent-c\r\nAccept: */*\r\nConnection: close\r\n\r\n");
        bool sent = net_send_all(fd, request.data, request.length);
        buffer_free(&request);

        // Connection: close means the server hangs up when it's done, so read to the end.
        Buffer response = { 0 };
        bool ok = sent;
        while (ok) {
            unsigned char chunk[16384];
            ssize_t received = net_receive(fd, chunk, sizeof chunk);
            if (received < 0) {
                ok = false;
            } else if (received == 0) {
                break;
            } else if (response.length + (size_t) received > MAX_RESPONSE_SIZE) {
                set_error("tracker response is too large");
                ok = false;
            } else {
                buffer_append(&response, chunk, (size_t) received);
            }
        }
        net_close(fd);
        url_free(&url);
        if (!ok) {
            buffer_free(&response);
            free(current);
            return false;
        }

        // Split the head from the body, keeping the head as a C string for searching.
        size_t head_length = 0;
        for (size_t i = 0; i + 3 < response.length; i++) {
            if (memcmp(response.data + i, "\r\n\r\n", 4) == 0) {
                head_length = i + 2; // keep the last header's CRLF
                break;
            }
        }
        if (head_length == 0 || sscanf((const char *) response.data, "HTTP/%*d.%*d %d", status) != 1) {
            set_error("tracker didn't send an HTTP response");
            buffer_free(&response);
            free(current);
            return false;
        }
        char *head = xstrndup((const char *) response.data, head_length);
        const unsigned char *payload = response.data + head_length + 2;
        size_t payload_length = response.length - head_length - 2;

        bool redirect = *status == 301 || *status == 302 || *status == 303 || *status == 307 || *status == 308;
        char *location = redirect ? find_header(head, "Location") : NULL;
        if (location != NULL) {
            free(head);
            buffer_free(&response);
            if (redirects >= MAX_REDIRECTS) {
                set_error("tracker redirected too many times");
                free(location);
                free(current);
                return false;
            }
            if (location[0] == '/') {
                // A path on the same server: keep our scheme and authority.
                const char *authority = current + strlen("http://");
                size_t authority_length = strcspn(authority, "/?#");
                Buffer next = { 0 };
                buffer_append(&next, current, (size_t) (authority - current) + authority_length);
                buffer_append_text(&next, location);
                buffer_append_byte(&next, '\0');
                free(location);
                location = (char *) next.data;
            }
            free(current);
            current = location;
            continue;
        }

        char *encoding = find_header(head, "Transfer-Encoding");
        char *content_length = find_header(head, "Content-Length");
        free(head);
        if (encoding != NULL && strcasecmp(encoding, "chunked") == 0) {
            ok = dechunk(payload, payload_length, body);
        } else {
            size_t length = payload_length;
            long long declared;
            if (content_length != NULL && parse_long(content_length, strlen(content_length), &declared)
                    && declared >= 0 && (unsigned long long) declared < length) {
                length = (size_t) declared;
            }
            buffer_append(body, payload, length);
        }
        free(encoding);
        free(content_length);
        buffer_free(&response);
        free(current);
        return ok;
    }
}

bool tracker_peers(const char *tracker_url, const unsigned char info_hash[SHA1_LENGTH],
                   long long bytes_left, PeerList *peers) {
    *peers = (PeerList) { 0 };
    if (tracker_url == NULL) {
        set_error("no tracker URL to ask for peers");
        return false;
    }

    Buffer url = { 0 };
    buffer_append_text(&url, tracker_url);
    buffer_append_byte(&url, strchr(tracker_url, '?') != NULL ? '&' : '?');
    buffer_append_text(&url, "info_hash=");
    percent_encode(info_hash, SHA1_LENGTH, &url);
    buffer_printf(&url, "&peer_id=%s&port=6881&uploaded=0&downloaded=0&left=%lld&compact=1",
                  peer_our_id(), bytes_left);
    buffer_append_byte(&url, '\0');

    int status = 0;
    Buffer body = { 0 };
    bool ok = http_get((const char *) url.data, &status, &body);
    buffer_free(&url);
    if (!ok) {
        buffer_free(&body);
        return false;
    }
    if (status != 200) {
        set_error("tracker answered with HTTP %d", status);
        buffer_free(&body);
        return false;
    }

    Bencode *answer = bencode_decode(body.data, body.length);
    buffer_free(&body);
    if (answer == NULL) {
        return false;
    }
    const Bencode *reason = bencode_get_typed(answer, "failure reason", BENCODE_STRING);
    if (reason != NULL) {
        set_error("tracker refused: %s", (const char *) reason->bytes);
        bencode_free(answer);
        return false;
    }
    const Bencode *compact = bencode_get_typed(answer, "peers", BENCODE_STRING);
    if (compact == NULL) {
        set_error("tracker didn't send a compact peer list");
        bencode_free(answer);
        return false;
    }

    // Compact format: 6 bytes per peer, a 4-byte IPv4 address then a 2-byte big-endian port.
    peers->items = xcalloc(compact->length / 6 + 1, sizeof *peers->items);
    for (size_t i = 0; i + 6 <= compact->length; i += 6) {
        const unsigned char *entry = compact->bytes + i;
        PeerAddress *peer = &peers->items[peers->count++];
        snprintf(peer->host, sizeof peer->host, "%u.%u.%u.%u", entry[0], entry[1], entry[2], entry[3]);
        peer->port = (entry[4] << 8) | entry[5];
    }
    bencode_free(answer);
    return true;
}

void peer_list_free(PeerList *peers) {
    free(peers->items);
    *peers = (PeerList) { 0 };
}
