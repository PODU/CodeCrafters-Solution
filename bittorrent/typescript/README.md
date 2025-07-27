# A BitTorrent client in TypeScript

My take on the [CodeCrafters "Build your own BitTorrent"](https://app.codecrafters.io/courses/bittorrent/overview)
challenge, including the magnet links extension. It can download a file from real
peers, starting from either a `.torrent` file or a magnet link.

## Commands

You'll need Bun 1.3. Nothing to install: the code only uses what the runtime ships with.

**Inspecting things:**

```sh
./your_program.sh decode 'd3:foo3:bare'          # bencode -> JSON
./your_program.sh info sample.torrent            # tracker, size, info hash, piece hashes
./your_program.sh peers sample.torrent           # ask the tracker who has the file
./your_program.sh handshake sample.torrent <ip>:<port>
```

**Downloading from a `.torrent` file:**

```sh
./your_program.sh download_piece -o /tmp/piece-0 sample.torrent 0
./your_program.sh download -o /tmp/sample.txt sample.torrent
```

**Magnet links:**

```sh
./your_program.sh magnet_parse "<magnet-link>"
./your_program.sh magnet_handshake "<magnet-link>"
./your_program.sh magnet_info "<magnet-link>"
./your_program.sh magnet_download_piece -o /tmp/piece-0 "<magnet-link>" 0
./your_program.sh magnet_download -o /tmp/file "<magnet-link>"
```

## How it fits together

| File | What it does |
| --- | --- |
| `app/main.ts` | Reads the command line and prints the results |
| `app/bencode.ts` | Decoding and encoding (see below) |
| `app/torrent.ts`, `app/magnet.ts` | What we know about a download, and where it came from |
| `app/tracker.ts` | HTTP announce, using the compact peer list |
| `app/peer.ts` | One connection to one peer (see below) |
| `app/downloader.ts` | Downloads from up to five peers at once (see below) |

**Bencode:** written by hand. The info hash is the SHA-1 of the info dictionary
exactly as encoded, so the round trip has to give back the same bytes. Strings stay
as raw bytes (`Buffer`), because piece hashes are binary.

**`PeerConnection`:**

- does the handshake
- sends `interested` and waits to be unchoked
- requests 16 KiB blocks, keeping five requests in flight so the connection never
  sits idle
- checks every finished piece against its SHA-1
- handles the extension protocol (BEP 10) and metadata exchange (BEP 9), for magnet links

**`Downloader`:** every peer gets an async worker that pulls pieces from a shared
queue. If a peer fails or sends a bad piece, the piece goes back on the queue for
another peer. Each piece is written straight to its place in the output file, so the
whole file never has to fit in memory.

## Limits

- **Single-file torrents only:** multi-file torrents aren't supported, and neither is
  metadata bigger than one 16 KiB piece. The challenge needs neither.
- **Download only:** it never uploads, and it uses HTTP trackers only (no UDP trackers, no DHT).
- **Integers up to 2^53:** bencoded integers become JavaScript numbers, so anything
  past `Number.MAX_SAFE_INTEGER` is rejected rather than rounded.
