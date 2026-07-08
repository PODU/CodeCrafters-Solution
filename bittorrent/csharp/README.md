# A BitTorrent client in C#

My take on the [CodeCrafters "Build your own BitTorrent"](https://app.codecrafters.io/courses/bittorrent/overview)
challenge, including the magnet links extension. It can download a file from real
peers, starting from either a `.torrent` file or a magnet link.

It's a port of my Java solution, with the same behavior and the same output. It
needs no NuGet packages: bencode and JSON are written by hand, and networking is
`System.Net`.

## Commands

You'll need .NET 10.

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
| `Bencode.cs` | Decoding and encoding (see below) |
| `Torrent.cs`, `Magnet.cs` | What we know about a download, and where it came from |
| `Tracker.cs` | HTTP announce, using the compact peer list |
| `PeerConnection.cs` | One connection to one peer (see below) |
| `Downloader.cs` | Downloads from up to five peers at once (see below) |
| `Program.cs` | Reads the arguments, runs the command, and prints `decode` output as JSON |

**Bencode:** written by hand. The info hash is the SHA-1 of the info dictionary
exactly as encoded, so the round trip has to give back the same bytes. Strings stay
as raw bytes, because piece hashes are binary. Dictionary keys are kept as Latin-1
strings in ordinal order, which is the byte order bencode wants.

**`PeerConnection`:**

- does the handshake
- sends `interested` and waits to be unchoked
- requests 16 KiB blocks, keeping five requests in flight so the connection never
  sits idle
- checks every finished piece against its SHA-1
- handles the extension protocol (BEP 10) and metadata exchange (BEP 9), for magnet links

**`Downloader`:** every peer gets a thread that pulls pieces from a shared queue. If a
peer fails or sends a bad piece, the piece goes back on the queue for another peer.
Each piece is written straight to its place in the output file, so the whole file
never has to fit in memory.

## Limits

- **Single-file torrents only:** multi-file torrents aren't supported, and neither is
  metadata bigger than one 16 KiB piece. The challenge needs neither.
- **Download only:** it never uploads, and it uses HTTP trackers only (no UDP trackers, no DHT).
