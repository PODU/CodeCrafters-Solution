# A BitTorrent client in Elixir

My take on the [CodeCrafters "Build your own BitTorrent"](https://app.codecrafters.io/courses/bittorrent/overview)
challenge, including the magnet links extension. It's a port of my Java solution.
It can download a file from real peers, starting from either a `.torrent` file or a
magnet link, with no dependencies beyond Elixir and Erlang/OTP.

## Commands

You'll need Elixir 1.18 or later (CodeCrafters runs 1.19).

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
| `lib/main.ex` | The escript entry point: one function clause per command |
| `lib/bencode.ex` | Decoding and encoding (see below) |
| `lib/json.ex` | Just enough JSON to print what `decode` decoded |
| `lib/torrent.ex`, `lib/magnet.ex` | What we know about a download, and where it came from |
| `lib/tracker.ex` | HTTP announce with `:httpc`, using the compact peer list |
| `lib/peer_connection.ex` | One connection to one peer, over `:gen_tcp` (see below) |
| `lib/downloader.ex` | Downloads from up to five peers at once (see below) |

**Bencode:** written by hand with binary pattern matching. The info hash is the
SHA-1 of the info dictionary exactly as encoded, so the round trip has to give
back the same bytes. Strings stay as raw binaries, because piece hashes are
binary, and dictionaries are re-encoded with their keys in byte order.

**`PeerConnection`:**

- does the handshake
- sends `interested` and waits to be unchoked
- requests 16 KiB blocks, keeping five requests in flight so the connection never
  sits idle
- checks every finished piece against its SHA-1
- handles the extension protocol (BEP 10) and metadata exchange (BEP 9), for magnet links

The connection is a struct holding the socket and what the peer has told us so
far (choked or not, its extension IDs), so each call hands back an updated copy.

**`Downloader`:** every peer gets a `Task` that pulls pieces from a shared queue,
kept in an `Agent`. If a peer fails or sends a bad piece, the piece goes back on
the queue for another peer. Each piece is written straight to its place in the
output file with `:file.pwrite`, so the whole file never has to fit in memory.

## Limits

- **Single-file torrents only:** multi-file torrents aren't supported, and neither is
  metadata bigger than one 16 KiB piece. The challenge needs neither.
- **Download only:** it never uploads, and it uses HTTP trackers only (no UDP trackers, no DHT).
