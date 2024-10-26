package main

import (
	"crypto/sha1"
	"encoding/hex"
	"fmt"
	"os"
	"strings"
)

// Torrent is what we need to know about a single-file torrent, whether it came
// from a .torrent file or a magnet link.
type Torrent struct {
	TrackerURL  string
	InfoHash    []byte
	Length      int64
	PieceLength int
	PieceHashes [][]byte
}

func torrentFromFile(path string) (*Torrent, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	decoded, err := bencodeDecode(data)
	if err != nil {
		return nil, err
	}
	metainfo, err := dictionary(decoded, "torrent file")
	if err != nil {
		return nil, err
	}
	announce, ok := metainfo["announce"].([]byte)
	if !ok {
		return nil, fmt.Errorf("torrent file has no announce URL")
	}
	info, err := dictionary(metainfo["info"], "info")
	if err != nil {
		return nil, err
	}
	// The info hash is the SHA-1 of the info dictionary exactly as bencoded.
	return torrentFromInfo(string(announce), info, sha1Sum(bencodeEncode(info)))
}

// torrentFromInfo is for magnet links, where the info dictionary arrives from a
// peer instead of a file.
func torrentFromInfo(trackerURL string, info map[string]any, infoHash []byte) (*Torrent, error) {
	pieces, ok := info["pieces"].([]byte)
	if !ok || len(pieces)%20 != 0 {
		return nil, fmt.Errorf("info dictionary has no valid piece hashes")
	}
	length, ok := info["length"].(int64)
	if !ok {
		return nil, fmt.Errorf("info dictionary has no length (multi-file torrents aren't supported)")
	}
	pieceLength, ok := info["piece length"].(int64)
	if !ok || pieceLength <= 0 {
		return nil, fmt.Errorf("info dictionary has no piece length")
	}
	var hashes [][]byte
	for i := 0; i < len(pieces); i += 20 {
		hashes = append(hashes, pieces[i:i+20])
	}
	return &Torrent{trackerURL, infoHash, length, int(pieceLength), hashes}, nil
}

// sizeOfPiece: every piece is PieceLength long except the last, which gets
// whatever is left over.
func (t *Torrent) sizeOfPiece(index int) int {
	start := int64(index) * int64(t.PieceLength)
	return int(min(int64(t.PieceLength), t.Length-start))
}

func (t *Torrent) describe() string {
	var text strings.Builder
	fmt.Fprintf(&text, "Tracker URL: %s\n", t.TrackerURL)
	fmt.Fprintf(&text, "Length: %d\n", t.Length)
	fmt.Fprintf(&text, "Info Hash: %s\n", hex.EncodeToString(t.InfoHash))
	fmt.Fprintf(&text, "Piece Length: %d\n", t.PieceLength)
	text.WriteString("Piece Hashes:")
	for _, hash := range t.PieceHashes {
		text.WriteString("\n" + hex.EncodeToString(hash))
	}
	return text.String()
}

func dictionary(value any, what string) (map[string]any, error) {
	d, ok := value.(map[string]any)
	if !ok {
		return nil, fmt.Errorf("%s isn't a bencoded dictionary", what)
	}
	return d, nil
}

func sha1Sum(data []byte) []byte {
	sum := sha1.Sum(data)
	return sum[:]
}
