#define _POSIX_C_SOURCE 200809L

#include "peer.h"

#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include "net.h"
#include "util.h"

#define PROTOCOL "BitTorrent protocol"
#define PROTOCOL_LENGTH 19
#define PEER_ID_LENGTH 20
#define BLOCK_SIZE (16 * 1024)
#define MAX_PENDING_REQUESTS 5
#define CONNECT_TIMEOUT_MS 10000
#define READ_TIMEOUT_MS 30000 /* a peer that goes quiet this long isn't coming back */
#define MAX_MESSAGE_LENGTH (1024 * 1024) /* far more than a 16 KiB block needs */

/* The ID we ask peers to use when they send us ut_metadata messages. Any value from 1 to 255 works. */
#define OUR_METADATA_EXTENSION_ID 16

/* Message IDs from the spec. */
enum {
    CHOKE = 0,
    UNCHOKE = 1,
    INTERESTED = 2,
    BITFIELD = 5,
    REQUEST = 6,
    PIECE = 7,
    EXTENDED = 20,
};

typedef struct {
    int id;
    unsigned char *payload;
    size_t length;
} Message;

struct PeerConnection {
    int socket;
    unsigned char remote_peer_id[PEER_ID_LENGTH];
    bool remote_supports_extensions;
    int remote_metadata_extension_id; /* -1 until the peer tells us */
    bool saw_bitfield;
    bool choked;
    bool sent_interested;

    /* Reads go through this buffer, so a 16 KiB block isn't a pile of tiny recv() calls. */
    unsigned char input[64 * 1024];
    size_t input_start;
    size_t input_end;
};

static char our_peer_id[PEER_ID_LENGTH + 1];
static pthread_once_t our_peer_id_once = PTHREAD_ONCE_INIT;

static void pick_peer_id(void) {
    static const char alphabet[] = "abcdefghijklmnopqrstuvwxyz0123456789";
    unsigned char random_bytes[PEER_ID_LENGTH];
    FILE *urandom = fopen("/dev/urandom", "rb");
    bool have_random = urandom != NULL && fread(random_bytes, 1, sizeof random_bytes, urandom) == sizeof random_bytes;
    if (urandom != NULL) {
        fclose(urandom);
    }
    if (!have_random) {
        srand((unsigned) time(NULL) ^ (unsigned) clock());
        for (size_t i = 0; i < sizeof random_bytes; i++) {
            random_bytes[i] = (unsigned char) rand();
        }
    }
    strcpy(our_peer_id, "-CT0001-"); // a client tag, as the common peer ID convention suggests
    for (size_t i = strlen(our_peer_id); i < PEER_ID_LENGTH; i++) {
        our_peer_id[i] = alphabet[random_bytes[i] % (sizeof alphabet - 1)];
    }
    our_peer_id[PEER_ID_LENGTH] = '\0';
}

const char *peer_our_id(void) {
    pthread_once(&our_peer_id_once, pick_peer_id);
    return our_peer_id;
}

/** Reads exactly `length` bytes. TCP may hand over a block in pieces, so keep going until we have it all. */
static bool read_exact(PeerConnection *connection, void *destination, size_t length) {
    unsigned char *out = destination;
    while (length > 0) {
        if (connection->input_start == connection->input_end) {
            ssize_t received = net_receive(connection->socket, connection->input, sizeof connection->input);
            if (received < 0) {
                return false;
            }
            if (received == 0) {
                set_error("peer closed the connection");
                return false;
            }
            connection->input_start = 0;
            connection->input_end = (size_t) received;
        }
        size_t available = connection->input_end - connection->input_start;
        size_t take = available < length ? available : length;
        memcpy(out, connection->input + connection->input_start, take);
        connection->input_start += take;
        out += take;
        length -= take;
    }
    return true;
}

static bool send_message(PeerConnection *connection, int id, const void *payload, size_t length) {
    Buffer message = { 0 };
    buffer_append_u32(&message, (uint32_t) (length + 1));
    buffer_append_byte(&message, (unsigned char) id);
    buffer_append(&message, payload, length);
    bool ok = net_send_all(connection->socket, message.data, message.length);
    buffer_free(&message);
    return ok;
}

/** Sends an extension message: our one-byte extension ID, then a bencoded dictionary. */
static bool send_extended(PeerConnection *connection, int extension_id, const Bencode *dictionary) {
    Buffer payload = { 0 };
    buffer_append_byte(&payload, (unsigned char) extension_id);
    bencode_encode(dictionary, &payload);
    bool ok = send_message(connection, EXTENDED, payload.data, payload.length);
    buffer_free(&payload);
    return ok;
}

static bool remember_extension_ids(PeerConnection *connection, const unsigned char *payload, size_t length) {
    Bencode *handshake = bencode_decode(payload + 1, length - 1);
    if (handshake == NULL) {
        return false;
    }
    const Bencode *id = bencode_get_typed(bencode_get_typed(handshake, "m", BENCODE_DICTIONARY),
                                          "ut_metadata", BENCODE_INTEGER);
    if (id != NULL) {
        connection->remote_metadata_extension_id = (int) id->integer;
    }
    bencode_free(handshake);
    return true;
}

/**
 * Reads the next message, skipping keep-alives, and keeps track of the
 * state messages (choke, unchoke, bitfield, extension handshake) along the way.
 * The caller frees message->payload.
 */
static bool next_message(PeerConnection *connection, Message *message) {
    while (true) {
        unsigned char header[4];
        if (!read_exact(connection, header, sizeof header)) {
            return false;
        }
        uint32_t length = read_u32(header);
        if (length == 0) {
            continue; // keep-alive
        }
        if (length > MAX_MESSAGE_LENGTH) {
            set_error("peer sent a %u-byte message, which is too big", (unsigned) length);
            return false;
        }
        unsigned char id;
        if (!read_exact(connection, &id, 1)) {
            return false;
        }
        message->id = id;
        message->length = length - 1;
        message->payload = xmalloc(message->length);
        if (!read_exact(connection, message->payload, message->length)) {
            free(message->payload);
            message->payload = NULL;
            return false;
        }

        switch (id) {
        case CHOKE: connection->choked = true; break;
        case UNCHOKE: connection->choked = false; break;
        case BITFIELD: connection->saw_bitfield = true; break;
        case EXTENDED:
            if (message->length > 0 && message->payload[0] == 0
                    && !remember_extension_ids(connection, message->payload, message->length)) {
                free(message->payload);
                message->payload = NULL;
                return false;
            }
            break;
        default: break;
        }
        return true;
    }
}

/** Reads and throws away one message, for when we only care about the state it changes. */
static bool skip_message(PeerConnection *connection) {
    Message message;
    if (!next_message(connection, &message)) {
        return false;
    }
    free(message.payload);
    return true;
}

static bool handshake(PeerConnection *connection, const unsigned char info_hash[SHA1_LENGTH], bool with_extensions) {
    unsigned char reserved[8] = { 0 };
    if (with_extensions) {
        reserved[5] = 0x10; // bit 20 from the right says "I support the extension protocol"
    }
    Buffer out = { 0 };
    buffer_append_byte(&out, PROTOCOL_LENGTH);
    buffer_append(&out, PROTOCOL, PROTOCOL_LENGTH);
    buffer_append(&out, reserved, sizeof reserved);
    buffer_append(&out, info_hash, SHA1_LENGTH);
    buffer_append(&out, peer_our_id(), PEER_ID_LENGTH);
    bool sent = net_send_all(connection->socket, out.data, out.length);
    buffer_free(&out);
    if (!sent) {
        return false;
    }

    unsigned char protocol_length;
    unsigned char protocol[255];
    unsigned char their_reserved[8];
    unsigned char their_info_hash[SHA1_LENGTH];
    if (!read_exact(connection, &protocol_length, 1)
            || !read_exact(connection, protocol, protocol_length)
            || !read_exact(connection, their_reserved, sizeof their_reserved)
            || !read_exact(connection, their_info_hash, SHA1_LENGTH)
            || !read_exact(connection, connection->remote_peer_id, PEER_ID_LENGTH)) {
        set_error("peer didn't answer with a BitTorrent handshake (%s)", last_error());
        return false;
    }
    if (protocol_length != PROTOCOL_LENGTH || memcmp(protocol, PROTOCOL, PROTOCOL_LENGTH) != 0) {
        set_error("peer didn't answer with a BitTorrent handshake");
        return false;
    }
    if (memcmp(their_info_hash, info_hash, SHA1_LENGTH) != 0) {
        set_error("peer is serving a different torrent");
        return false;
    }
    connection->remote_supports_extensions = (their_reserved[5] & 0x10) != 0;
    return true;
}

PeerConnection *peer_open(const char *host, int port, const unsigned char info_hash[SHA1_LENGTH], bool with_extensions) {
    int fd = net_connect(host, port, CONNECT_TIMEOUT_MS, READ_TIMEOUT_MS);
    if (fd < 0) {
        return NULL;
    }
    PeerConnection *connection = xcalloc(1, sizeof *connection);
    connection->socket = fd;
    connection->remote_metadata_extension_id = -1;
    connection->choked = true;
    if (!handshake(connection, info_hash, with_extensions)) {
        peer_close(connection);
        return NULL;
    }
    return connection;
}

const unsigned char *peer_remote_id(const PeerConnection *connection) {
    return connection->remote_peer_id;
}

int peer_metadata_extension_id(const PeerConnection *connection) {
    return connection->remote_metadata_extension_id;
}

bool peer_exchange_extension_handshakes(PeerConnection *connection) {
    while (!connection->saw_bitfield) {
        if (!skip_message(connection)) {
            return false;
        }
    }
    if (!connection->remote_supports_extensions) {
        return true;
    }

    // {"m": {"ut_metadata": 16}}
    Bencode *extensions = bencode_new_dictionary();
    bencode_put(extensions, "ut_metadata", strlen("ut_metadata"), bencode_new_integer(OUR_METADATA_EXTENSION_ID));
    Bencode *dictionary = bencode_new_dictionary();
    bencode_put(dictionary, "m", 1, extensions);
    bool sent = send_extended(connection, 0, dictionary);
    bencode_free(dictionary);
    if (!sent) {
        return false;
    }

    while (connection->remote_metadata_extension_id < 0) {
        if (!skip_message(connection)) {
            return false;
        }
    }
    return true;
}

Bencode *peer_fetch_metadata(PeerConnection *connection, const unsigned char info_hash[SHA1_LENGTH]) {
    if (connection->remote_metadata_extension_id < 0) {
        set_error("peer doesn't support the metadata extension");
        return NULL;
    }
    // {"msg_type": 0, "piece": 0}: a request for the first (and, for us, only) metadata piece.
    Bencode *request = bencode_new_dictionary();
    bencode_put(request, "msg_type", strlen("msg_type"), bencode_new_integer(0));
    bencode_put(request, "piece", strlen("piece"), bencode_new_integer(0));
    bool sent = send_extended(connection, connection->remote_metadata_extension_id, request);
    bencode_free(request);
    if (!sent) {
        return NULL;
    }

    while (true) {
        Message message;
        if (!next_message(connection, &message)) {
            return NULL;
        }
        if (message.id != EXTENDED || message.length == 0 || message.payload[0] != OUR_METADATA_EXTENSION_ID) {
            free(message.payload);
            continue;
        }
        // The payload is a bencoded header, and the metadata itself follows straight after it.
        const unsigned char *body = message.payload + 1;
        size_t body_length = message.length - 1;
        size_t header_end;
        Bencode *header = bencode_decode_prefix(body, body_length, &header_end);
        if (header == NULL) {
            free(message.payload);
            return NULL;
        }
        const Bencode *type = bencode_get_typed(header, "msg_type", BENCODE_INTEGER);
        bool data = type != NULL && type->integer == 1;
        bencode_free(header);
        if (!data) {
            set_error("peer rejected our metadata request");
            free(message.payload);
            return NULL;
        }

        const unsigned char *metadata = body + header_end;
        size_t metadata_length = body_length - header_end;
        unsigned char hash[SHA1_LENGTH];
        sha1(metadata, metadata_length, hash);
        if (memcmp(hash, info_hash, SHA1_LENGTH) != 0) {
            set_error("metadata from peer doesn't match the info hash");
            free(message.payload);
            return NULL;
        }
        Bencode *info = bencode_decode(metadata, metadata_length);
        free(message.payload);
        if (info != NULL && info->type != BENCODE_DICTIONARY) {
            set_error("metadata from peer isn't a dictionary");
            bencode_free(info);
            return NULL;
        }
        return info;
    }
}

unsigned char *peer_download_piece(PeerConnection *connection, int index, int size,
                                   const unsigned char expected_hash[SHA1_LENGTH]) {
    if (!connection->sent_interested) {
        if (!send_message(connection, INTERESTED, NULL, 0)) {
            return NULL;
        }
        connection->sent_interested = true;
    }
    while (connection->choked) {
        if (!skip_message(connection)) {
            return NULL;
        }
    }

    unsigned char *piece = xmalloc((size_t) size);
    int block_count = (size + BLOCK_SIZE - 1) / BLOCK_SIZE;
    int requested = 0;
    int received = 0;
    while (received < block_count) {
        // Asking for one block at a time means a round trip per block. A few at once keeps the pipe full.
        while (requested < block_count && requested - received < MAX_PENDING_REQUESTS) {
            int begin = requested * BLOCK_SIZE;
            int length = size - begin < BLOCK_SIZE ? size - begin : BLOCK_SIZE;
            Buffer request = { 0 };
            buffer_append_u32(&request, (uint32_t) index);
            buffer_append_u32(&request, (uint32_t) begin);
            buffer_append_u32(&request, (uint32_t) length);
            bool sent = send_message(connection, REQUEST, request.data, request.length);
            buffer_free(&request);
            if (!sent) {
                free(piece);
                return NULL;
            }
            requested++;
        }

        Message message;
        if (!next_message(connection, &message)) {
            free(piece);
            return NULL;
        }
        if (message.id == CHOKE) {
            set_error("peer choked us mid-piece");
            free(message.payload);
            free(piece);
            return NULL;
        }
        if (message.id != PIECE || message.length < 8) {
            free(message.payload);
            continue;
        }
        uint32_t piece_index = read_u32(message.payload);
        uint32_t begin = read_u32(message.payload + 4);
        size_t block_length = message.length - 8;
        if (piece_index == (uint32_t) index) {
            if (begin > (uint32_t) size || block_length > (size_t) size - begin) {
                set_error("peer sent a block outside piece %d", index);
                free(message.payload);
                free(piece);
                return NULL;
            }
            memcpy(piece + begin, message.payload + 8, block_length);
            received++;
        }
        free(message.payload);
    }

    unsigned char hash[SHA1_LENGTH];
    sha1(piece, (size_t) size, hash);
    if (memcmp(hash, expected_hash, SHA1_LENGTH) != 0) {
        set_error("piece %d failed its hash check", index);
        free(piece);
        return NULL;
    }
    return piece;
}

void peer_close(PeerConnection *connection) {
    if (connection != NULL) {
        net_close(connection->socket);
        free(connection);
    }
}
