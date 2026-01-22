# A BitTorrent client in Kotlin

My take on the [CodeCrafters "Build your own BitTorrent"](https://app.codecrafters.io/courses/bittorrent/overview)
challenge, including the magnet links extension. It can download a file from real
peers, starting from either a `.torrent` file or a magnet link. It's a port of my
Java solution.

## Commands

You'll need Gradle and Java 24 or newer. Gradle fetches the Kotlin 2.3 compiler itself.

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
| `Bencode.kt` | Decoding and encoding (see below) |
| `Json.kt` | Prints decoded bencode as JSON for `decode` |
| `Torrent.kt`, `Magnet.kt` | What we know about a download, and where it came from |
| `Tracker.kt` | HTTP announce, using the compact peer list |
| `PeerConnection.kt` | One connection to one peer (see below) |
| `Downloader.kt` | Downloads from up to five peers at once (see below) |
| `Main.kt` | Reads the arguments and runs the command |

The files are in `app/src/main/kotlin`, the layout the CodeCrafters Gradle starter uses.

**Bencode:** written by hand. The info hash is the SHA-1 of the info dictionary
exactly as encoded, so the round trip has to give back the same bytes. Strings stay
as raw bytes, because piece hashes are binary.

**`PeerConnection.kt`:**

- does the handshake
- sends `interested` and waits to be unchoked
- requests 16 KiB blocks, keeping five requests in flight so the connection never
  sits idle
- checks every finished piece against its SHA-1
- handles the extension protocol (BEP 10) and metadata exchange (BEP 9), for magnet links

**`Downloader.kt`:** every peer gets a thread that pulls pieces from a shared queue. If a
peer fails or sends a bad piece, the piece goes back on the queue for another peer.
Each piece is written straight to its place in the output file, so the whole file
never has to fit in memory.

## Limits

- **Single-file torrents only:** multi-file torrents aren't supported, and neither is
  metadata bigger than one 16 KiB piece. The challenge needs neither.
- **Download only:** it never uploads, and it uses HTTP trackers only (no UDP trackers, no DHT).
