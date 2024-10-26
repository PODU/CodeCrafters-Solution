package main

import (
	"fmt"
	"io"
	"net"
	"net/http"
	"strconv"
	"strings"
	"time"
)

// trackerPeers asks an HTTP tracker which peers have the torrent.
func trackerPeers(trackerURL string, infoHash []byte, bytesLeft int64) ([]string, error) {
	query := "info_hash=" + percentEncode(infoHash) +
		"&peer_id=" + ourPeerID +
		"&port=6881&uploaded=0&downloaded=0" +
		"&left=" + strconv.FormatInt(bytesLeft, 10) +
		"&compact=1"
	separator := "?"
	if strings.Contains(trackerURL, "?") {
		separator = "&"
	}

	client := &http.Client{Timeout: 20 * time.Second} // follows redirects by default
	response, err := client.Get(trackerURL + separator + query)
	if err != nil {
		return nil, err
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("tracker answered with HTTP %d", response.StatusCode)
	}
	body, err := io.ReadAll(response.Body)
	if err != nil {
		return nil, err
	}

	decoded, err := bencodeDecode(body)
	if err != nil {
		return nil, err
	}
	answer, err := dictionary(decoded, "tracker response")
	if err != nil {
		return nil, err
	}
	if reason, ok := answer["failure reason"].([]byte); ok {
		return nil, fmt.Errorf("tracker refused: %s", reason)
	}
	compact, ok := answer["peers"].([]byte)
	if !ok {
		return nil, fmt.Errorf("tracker response has no compact peer list")
	}
	return decodeCompactPeers(compact), nil
}

// decodeCompactPeers: 6 bytes per peer, a 4-byte IPv4 address then a 2-byte
// big-endian port.
func decodeCompactPeers(compact []byte) []string {
	var peers []string
	for i := 0; i+6 <= len(compact); i += 6 {
		ip := net.IP(compact[i : i+4]).String()
		port := int(compact[i+4])<<8 | int(compact[i+5])
		peers = append(peers, net.JoinHostPort(ip, strconv.Itoa(port)))
	}
	return peers
}

// percentEncode URL-encodes raw bytes. The info hash is binary, so it can't go
// through the text-oriented escaping functions.
func percentEncode(data []byte) string {
	var encoded strings.Builder
	for _, b := range data {
		unreserved := (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') ||
			b == '-' || b == '_' || b == '.' || b == '~'
		if unreserved {
			encoded.WriteByte(b)
		} else {
			fmt.Fprintf(&encoded, "%%%02X", b)
		}
	}
	return encoded.String()
}
