package main

import (
	"encoding/hex"
	"fmt"
	"net/url"
	"strings"
)

// Magnet is a magnet link: magnet:?xt=urn:btih:<hex info hash>&dn=<name>&tr=<tracker url>
type Magnet struct {
	InfoHash   []byte
	Name       string
	TrackerURL string
	HasTracker bool
}

const hashPrefix = "urn:btih:"

func parseMagnet(link string) (*Magnet, error) {
	if !strings.HasPrefix(link, "magnet:?") {
		return nil, fmt.Errorf("not a magnet link: %s", link)
	}
	magnet := &Magnet{}
	for _, parameter := range strings.Split(strings.TrimPrefix(link, "magnet:?"), "&") {
		key, rawValue, found := strings.Cut(parameter, "=")
		if !found {
			continue
		}
		value, err := url.QueryUnescape(rawValue)
		if err != nil {
			return nil, fmt.Errorf("bad magnet parameter %q: %v", parameter, err)
		}
		switch key {
		case "xt":
			if strings.HasPrefix(value, hashPrefix) {
				hash, err := hex.DecodeString(strings.TrimPrefix(value, hashPrefix))
				if err != nil {
					return nil, fmt.Errorf("bad info hash in magnet link: %v", err)
				}
				magnet.InfoHash = hash
			}
		case "dn":
			magnet.Name = value
		case "tr":
			if !magnet.HasTracker { // we only use the first tracker
				magnet.TrackerURL = value
				magnet.HasTracker = true
			}
		}
	}
	if magnet.InfoHash == nil {
		return nil, fmt.Errorf("magnet link has no xt=urn:btih: info hash")
	}
	return magnet, nil
}
