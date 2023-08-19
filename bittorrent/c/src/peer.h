/*
 * One TCP connection to one peer, speaking the BitTorrent peer protocol
 * (BEP 3) and the extension protocol (BEP 10).
 */
#ifndef BITTORRENT_PEER_H
#define BITTORRENT_PEER_H

#include <stdbool.h>

#include "bencode.h"
#include "sha1.h"

typedef struct PeerConnection PeerConnection;

/** Our peer ID, picked once per run. Letters and digits only, so it can go into the tracker URL as-is. */
const char *peer_our_id(void);

/** Connects and does the opening handshake. With extensions on, we also say we speak BEP 10. NULL on failure. */
PeerConnection *peer_open(const char *host, int port, const unsigned char info_hash[SHA1_LENGTH], bool with_extensions);

const unsigned char *peer_remote_id(const PeerConnection *connection);

/** The peer's ID for ut_metadata, or -1 if it doesn't support it. */
int peer_metadata_extension_id(const PeerConnection *connection);

/**
 * Waits for the peer's bitfield, then trades extension handshakes if the
 * peer supports them. Afterwards we know which ID it wants for ut_metadata.
 */
bool peer_exchange_extension_handshakes(PeerConnection *connection);

/** Asks for the torrent's info dictionary over ut_metadata (BEP 9), and checks it against the info hash. */
Bencode *peer_fetch_metadata(PeerConnection *connection, const unsigned char info_hash[SHA1_LENGTH]);

/** Downloads one piece in 16 KiB blocks, keeping a few requests in flight, and checks its hash. Caller frees. */
unsigned char *peer_download_piece(PeerConnection *connection, int index, int size,
                                   const unsigned char expected_hash[SHA1_LENGTH]);

void peer_close(PeerConnection *connection);

#endif
