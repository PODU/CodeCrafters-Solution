#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "bencode.h"
#include "downloader.h"
#include "json.h"
#include "magnet.h"
#include "peer.h"
#include "torrent.h"
#include "tracker.h"
#include "util.h"

/* Magnet links don't tell us the file size, but trackers want a "left" value, and any non-zero one does. */
#define UNKNOWN_LENGTH 999

#define PEER_ID_LENGTH 20

static int argument_count;
static char **arguments;

/** The i-th argument after the command, or NULL (with last_error()) if there isn't one. */
static const char *arg(int i) {
    if (i >= argument_count) {
        set_error("missing argument for %s", arguments[0]);
        return NULL;
    }
    return arguments[i];
}

static bool parse_number(const char *text, int *value) {
    if (!parse_int(text, value)) {
        set_error("For input string: \"%s\"", text);
        return false;
    }
    return true;
}

static bool parse_peer(const char *text, PeerAddress *peer) {
    const char *colon = strrchr(text, ':');
    if (colon == NULL) {
        set_error("peer should look like <ip>:<port>, got %s", text);
        return false;
    }
    int port;
    if (!parse_number(colon + 1, &port)) {
        return false;
    }
    snprintf(peer->host, sizeof peer->host, "%.*s", (int) (colon - text), text);
    peer->port = (uint16_t) port;
    return true;
}

static void print_hex(const char *label, const unsigned char *bytes, size_t length) {
    char *hex = xmalloc(2 * length + 1);
    hex_encode(bytes, length, hex);
    printf("%s%s\n", label, hex);
    free(hex);
}

static bool load_torrent(int i, Torrent *torrent) {
    const char *path = arg(i);
    return path != NULL && torrent_from_file(path, torrent);
}

static bool decode_command(void) {
    const char *text = arg(1);
    if (text == NULL) {
        return false;
    }
    Bencode *value = bencode_decode((const unsigned char *) text, strlen(text));
    if (value == NULL) {
        return false;
    }
    Buffer json = { 0 };
    json_write(value, &json);
    fwrite(json.data, 1, json.length, stdout);
    printf("\n");
    buffer_free(&json);
    bencode_free(value);
    return true;
}

static bool info_command(void) {
    Torrent torrent;
    if (!load_torrent(1, &torrent)) {
        return false;
    }
    torrent_describe(&torrent, stdout);
    torrent_free(&torrent);
    return true;
}

static bool peers_command(void) {
    Torrent torrent;
    if (!load_torrent(1, &torrent)) {
        return false;
    }
    PeerList peers;
    bool ok = tracker_peers(torrent.tracker_url, torrent.info_hash, torrent.length, &peers);
    for (size_t i = 0; ok && i < peers.count; i++) {
        printf("%s:%d\n", peers.items[i].host, peers.items[i].port);
    }
    peer_list_free(&peers);
    torrent_free(&torrent);
    return ok;
}

static bool handshake_command(void) {
    Torrent torrent;
    if (!load_torrent(1, &torrent)) {
        return false;
    }
    PeerAddress peer;
    const char *address = arg(2);
    bool ok = address != NULL && parse_peer(address, &peer);
    PeerConnection *connection = ok ? peer_open(peer.host, peer.port, torrent.info_hash, false) : NULL;
    if (connection != NULL) {
        print_hex("Peer ID: ", peer_remote_id(connection), PEER_ID_LENGTH);
        peer_close(connection);
    }
    torrent_free(&torrent);
    return connection != NULL;
}

/**
 * Asks the tracker for peers, then downloads one piece (when piece_argument
 * is set) or the whole file. Takes ownership of `torrent`.
 */
static bool download_command(Torrent *torrent, bool with_extensions, int piece_argument) {
    const char *output = arg(2);
    PeerList peers = { 0 };
    bool ok = output != NULL && tracker_peers(torrent->tracker_url, torrent->info_hash, torrent->length, &peers);
    if (ok && piece_argument > 0) {
        const char *index_text = arg(piece_argument);
        int index;
        ok = index_text != NULL && parse_number(index_text, &index)
                && download_piece(torrent, &peers, with_extensions, index, output);
    } else if (ok) {
        ok = download_all(torrent, &peers, with_extensions, output);
    }
    peer_list_free(&peers);
    torrent_free(torrent);
    return ok;
}

static bool load_magnet(int i, Magnet *magnet) {
    const char *link = arg(i);
    return link != NULL && magnet_parse(link, magnet);
}

static bool magnet_parse_command(void) {
    Magnet magnet;
    if (!load_magnet(1, &magnet)) {
        return false;
    }
    printf("Tracker URL: %s\n", magnet.tracker_url == NULL ? "null" : magnet.tracker_url);
    print_hex("Info Hash: ", magnet.info_hash, SHA1_LENGTH);
    magnet_free(&magnet);
    return true;
}

static bool magnet_handshake_command(void) {
    Magnet magnet;
    if (!load_magnet(1, &magnet)) {
        return false;
    }
    PeerList peers;
    bool ok = tracker_peers(magnet.tracker_url, magnet.info_hash, UNKNOWN_LENGTH, &peers);
    bool done = false;
    for (size_t i = 0; ok && !done && i < peers.count; i++) {
        PeerConnection *connection = peer_open(peers.items[i].host, peers.items[i].port, magnet.info_hash, true);
        if (connection != NULL && peer_exchange_extension_handshakes(connection)) {
            print_hex("Peer ID: ", peer_remote_id(connection), PEER_ID_LENGTH);
            if (peer_metadata_extension_id(connection) >= 0) {
                printf("Peer Metadata Extension ID: %d\n", peer_metadata_extension_id(connection));
            }
            done = true;
        } else {
            fprintf(stderr, "Skipping peer %s:%d: %s\n", peers.items[i].host, peers.items[i].port, last_error());
        }
        peer_close(connection);
    }
    if (ok && !done) {
        set_error("couldn't complete a handshake with any peer");
    }
    peer_list_free(&peers);
    magnet_free(&magnet);
    return done;
}

/** Turns a magnet link into a full torrent by asking peers for the info dictionary, one peer at a time. */
static bool magnet_torrent(int i, Torrent *torrent) {
    Magnet magnet;
    if (!load_magnet(i, &magnet)) {
        return false;
    }
    PeerList peers;
    bool ok = tracker_peers(magnet.tracker_url, magnet.info_hash, UNKNOWN_LENGTH, &peers);
    bool done = false;
    for (size_t p = 0; ok && !done && p < peers.count; p++) {
        PeerConnection *connection = peer_open(peers.items[p].host, peers.items[p].port, magnet.info_hash, true);
        Bencode *info = NULL;
        if (connection != NULL && peer_exchange_extension_handshakes(connection)) {
            info = peer_fetch_metadata(connection, magnet.info_hash);
        }
        done = info != NULL && torrent_from_info(magnet.tracker_url, info, magnet.info_hash, torrent);
        if (!done) {
            fprintf(stderr, "Skipping peer %s:%d: %s\n", peers.items[p].host, peers.items[p].port, last_error());
        }
        bencode_free(info);
        peer_close(connection);
    }
    if (ok && !done) {
        set_error("no peer would give us the torrent's metadata");
    }
    peer_list_free(&peers);
    magnet_free(&magnet);
    return done;
}

static bool magnet_info_command(void) {
    Torrent torrent;
    if (!magnet_torrent(1, &torrent)) {
        return false;
    }
    torrent_describe(&torrent, stdout);
    torrent_free(&torrent);
    return true;
}

/* Commands that take -o <output> have their other arguments after it, as in the Java version. */

static bool download_piece_command(void) {
    Torrent torrent;
    return load_torrent(3, &torrent) && download_command(&torrent, false, 4);
}

static bool download_all_command(void) {
    Torrent torrent;
    return load_torrent(3, &torrent) && download_command(&torrent, false, 0);
}

static bool magnet_download_piece_command(void) {
    Torrent torrent;
    return magnet_torrent(3, &torrent) && download_command(&torrent, true, 4);
}

static bool magnet_download_command(void) {
    Torrent torrent;
    return magnet_torrent(3, &torrent) && download_command(&torrent, true, 0);
}

typedef struct {
    const char *name;
    bool (*run)(void);
} Command;

static const Command commands[] = {
    { "decode", decode_command },
    { "info", info_command },
    { "peers", peers_command },
    { "handshake", handshake_command },
    { "download_piece", download_piece_command },
    { "download", download_all_command },
    { "magnet_parse", magnet_parse_command },
    { "magnet_handshake", magnet_handshake_command },
    { "magnet_info", magnet_info_command },
    { "magnet_download_piece", magnet_download_piece_command },
    { "magnet_download", magnet_download_command },
};

int main(int argc, char *argv[]) {
    // Write output straight away, so nothing is lost if we exit early.
    setvbuf(stdout, NULL, _IONBF, 0);
    setvbuf(stderr, NULL, _IONBF, 0);

    if (argc < 3) {
        fprintf(stderr, "Usage: ./your_program.sh <command> [args...]\n");
        return 1;
    }
    argument_count = argc - 1;
    arguments = argv + 1;

    for (size_t i = 0; i < sizeof commands / sizeof commands[0]; i++) {
        if (strcmp(arguments[0], commands[i].name) == 0) {
            if (!commands[i].run()) {
                fprintf(stderr, "Error: %s\n", last_error());
                return 1;
            }
            return 0;
        }
    }
    fprintf(stderr, "Unknown command: %s\n", arguments[0]);
    return 1;
}
