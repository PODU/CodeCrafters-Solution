package main

import (
	"bytes"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"os"
	"sort"
	"strconv"
	"strings"
)

// Magnet links don't tell us the file size, but trackers want a "left" value, and any non-zero one does.
const unknownLength = 999

func main() {
	args := os.Args[1:]
	if len(args) < 2 {
		fmt.Fprintln(os.Stderr, "Usage: ./your_program.sh <command> [args...]")
		os.Exit(1)
	}
	if err := run(args); err != nil {
		fmt.Fprintln(os.Stderr, "Error: "+err.Error())
		os.Exit(1)
	}
}

func run(args []string) error {
	switch args[0] {
	case "decode":
		value, err := bencodeDecode([]byte(args[1]))
		if err != nil {
			return err
		}
		fmt.Println(toJSON(value))
	case "info":
		torrent, err := torrentFromFile(args[1])
		if err != nil {
			return err
		}
		fmt.Println(torrent.describe())
	case "peers":
		torrent, err := torrentFromFile(args[1])
		if err != nil {
			return err
		}
		peers, err := trackerPeers(torrent.TrackerURL, torrent.InfoHash, torrent.Length)
		if err != nil {
			return err
		}
		for _, peer := range peers {
			fmt.Println(peer)
		}
	case "handshake":
		if err := needArgs(args, 3); err != nil {
			return err
		}
		torrent, err := torrentFromFile(args[1])
		if err != nil {
			return err
		}
		connection, err := openPeer(args[2], torrent.InfoHash, false)
		if err != nil {
			return err
		}
		defer connection.Close()
		fmt.Println("Peer ID: " + hex.EncodeToString(connection.remotePeerID))
	case "download_piece", "magnet_download_piece":
		if err := needArgs(args, 5); err != nil {
			return err
		}
		index, err := strconv.Atoi(args[4])
		if err != nil {
			return fmt.Errorf("bad piece index %q", args[4])
		}
		downloader, err := downloaderFor(args[0] == "magnet_download_piece", args[3])
		if err != nil {
			return err
		}
		return downloader.downloadPiece(index, args[2])
	case "download", "magnet_download":
		if err := needArgs(args, 4); err != nil {
			return err
		}
		downloader, err := downloaderFor(args[0] == "magnet_download", args[3])
		if err != nil {
			return err
		}
		return downloader.downloadAll(args[2])
	case "magnet_parse":
		magnet, err := parseMagnet(args[1])
		if err != nil {
			return err
		}
		tracker := magnet.TrackerURL
		if !magnet.HasTracker {
			tracker = "null"
		}
		fmt.Println("Tracker URL: " + tracker)
		fmt.Println("Info Hash: " + hex.EncodeToString(magnet.InfoHash))
	case "magnet_handshake":
		magnet, err := parseMagnet(args[1])
		if err != nil {
			return err
		}
		return magnetHandshake(magnet)
	case "magnet_info":
		magnet, err := parseMagnet(args[1])
		if err != nil {
			return err
		}
		torrent, err := magnetTorrent(magnet)
		if err != nil {
			return err
		}
		fmt.Println(torrent.describe())
	default:
		fmt.Fprintln(os.Stderr, "Unknown command: "+args[0])
		os.Exit(1)
	}
	return nil
}

func needArgs(args []string, count int) error {
	if len(args) < count {
		return fmt.Errorf("%s needs %d argument(s)", args[0], count-1)
	}
	return nil
}

// downloaderFor builds a downloader from a .torrent file or, with
// withExtensions, from a magnet link.
func downloaderFor(withExtensions bool, source string) (*Downloader, error) {
	var torrent *Torrent
	var err error
	if withExtensions {
		var magnet *Magnet
		if magnet, err = parseMagnet(source); err == nil {
			torrent, err = magnetTorrent(magnet)
		}
	} else {
		torrent, err = torrentFromFile(source)
	}
	if err != nil {
		return nil, err
	}
	peers, err := trackerPeers(torrent.TrackerURL, torrent.InfoHash, torrent.Length)
	if err != nil {
		return nil, err
	}
	return &Downloader{torrent: torrent, peers: peers, withExtensions: withExtensions}, nil
}

func magnetHandshake(magnet *Magnet) error {
	peers, err := trackerPeers(magnet.TrackerURL, magnet.InfoHash, unknownLength)
	if err != nil {
		return err
	}
	for _, peer := range peers {
		err := func() error {
			connection, err := openPeer(peer, magnet.InfoHash, true)
			if err != nil {
				return err
			}
			defer connection.Close()
			if err := connection.exchangeExtensionHandshakes(); err != nil {
				return err
			}
			fmt.Println("Peer ID: " + hex.EncodeToString(connection.remotePeerID))
			if connection.remoteMetadataID >= 0 {
				fmt.Printf("Peer Metadata Extension ID: %d\n", connection.remoteMetadataID)
			}
			return nil
		}()
		if err == nil {
			return nil
		}
		fmt.Fprintf(os.Stderr, "Skipping peer %s: %v\n", peer, err)
	}
	return fmt.Errorf("couldn't complete a handshake with any peer")
}

// magnetTorrent turns a magnet link into a full torrent by asking peers for
// the info dictionary, one peer at a time.
func magnetTorrent(magnet *Magnet) (*Torrent, error) {
	peers, err := trackerPeers(magnet.TrackerURL, magnet.InfoHash, unknownLength)
	if err != nil {
		return nil, err
	}
	for _, peer := range peers {
		torrent, err := func() (*Torrent, error) {
			connection, err := openPeer(peer, magnet.InfoHash, true)
			if err != nil {
				return nil, err
			}
			defer connection.Close()
			if err := connection.exchangeExtensionHandshakes(); err != nil {
				return nil, err
			}
			info, err := connection.fetchMetadata(magnet.InfoHash)
			if err != nil {
				return nil, err
			}
			return torrentFromInfo(magnet.TrackerURL, info, magnet.InfoHash)
		}()
		if err == nil {
			return torrent, nil
		}
		fmt.Fprintf(os.Stderr, "Skipping peer %s: %v\n", peer, err)
	}
	return nil, fmt.Errorf("no peer would give us the torrent's metadata")
}

// toJSON prints a decoded bencode value as compact JSON, byte strings shown as
// UTF-8 text and dictionary keys in sorted order. HTML characters are left alone.
func toJSON(value any) string {
	var out strings.Builder
	writeJSON(value, &out)
	return out.String()
}

func writeJSON(value any, out *strings.Builder) {
	switch v := value.(type) {
	case []byte:
		writeJSONString(string(v), out)
	case int64:
		out.WriteString(strconv.FormatInt(v, 10))
	case []any:
		out.WriteByte('[')
		for i, item := range v {
			if i > 0 {
				out.WriteByte(',')
			}
			writeJSON(item, out)
		}
		out.WriteByte(']')
	case map[string]any:
		keys := make([]string, 0, len(v))
		for key := range v {
			keys = append(keys, key)
		}
		sort.Strings(keys)
		out.WriteByte('{')
		for i, key := range keys {
			if i > 0 {
				out.WriteByte(',')
			}
			writeJSONString(key, out)
			out.WriteByte(':')
			writeJSON(v[key], out)
		}
		out.WriteByte('}')
	}
}

func writeJSONString(text string, out *strings.Builder) {
	// Bytes that aren't valid UTF-8 become U+FFFD, as they would when decoded as text.
	text = string([]rune(text))
	var buffer bytes.Buffer
	encoder := json.NewEncoder(&buffer)
	encoder.SetEscapeHTML(false)
	encoder.Encode(text) // a string always encodes
	out.WriteString(strings.TrimSuffix(buffer.String(), "\n"))
}
