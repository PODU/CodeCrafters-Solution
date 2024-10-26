package main

import (
	"bufio"
	"bytes"
	"crypto/rand"
	"encoding/binary"
	"fmt"
	"io"
	"math/big"
	"net"
	"time"
)

// Picked once per run. Letters and digits only, so it can go into the tracker URL as-is.
var ourPeerID = randomPeerID()

var protocol = []byte("BitTorrent protocol")

const (
	blockSize          = 16 * 1024
	maxPendingRequests = 5

	// The ID we ask peers to use when they send us ut_metadata messages. Any value from 1 to 255 works.
	ourMetadataExtensionID = 16

	connectTimeout = 10 * time.Second
	readTimeout    = 30 * time.Second // a peer that goes quiet this long isn't coming back
)

// Message IDs from the spec.
const (
	msgChoke      = 0
	msgUnchoke    = 1
	msgInterested = 2
	msgBitfield   = 5
	msgRequest    = 6
	msgPiece      = 7
	msgExtended   = 20
)

type message struct {
	id      byte
	payload []byte
}

// PeerConnection is one TCP connection to one peer, speaking the BitTorrent
// peer protocol (BEP 3) and the extension protocol (BEP 10).
type PeerConnection struct {
	conn net.Conn
	in   *bufio.Reader
	out  *bufio.Writer

	remotePeerID             []byte
	remoteSupportsExtensions bool
	remoteMetadataID         int // -1 until the peer tells us one
	sawBitfield              bool
	choked                   bool
	sentInterested           bool
}

// openPeer connects and does the opening handshake. With extensions on, we
// also say we speak BEP 10.
func openPeer(peer string, infoHash []byte, withExtensions bool) (*PeerConnection, error) {
	conn, err := net.DialTimeout("tcp", peer, connectTimeout)
	if err != nil {
		return nil, err
	}
	p := &PeerConnection{conn: conn, in: bufio.NewReader(conn), out: bufio.NewWriter(conn), choked: true, remoteMetadataID: -1}
	if err := p.handshake(infoHash, withExtensions); err != nil {
		conn.Close()
		return nil, err
	}
	return p, nil
}

func (p *PeerConnection) handshake(infoHash []byte, withExtensions bool) error {
	reserved := make([]byte, 8)
	if withExtensions {
		reserved[5] = 0x10 // bit 20 from the right says "I support the extension protocol"
	}
	p.out.WriteByte(byte(len(protocol)))
	p.out.Write(protocol)
	p.out.Write(reserved)
	p.out.Write(infoHash)
	p.out.WriteString(ourPeerID)
	if err := p.out.Flush(); err != nil {
		return err
	}

	p.conn.SetReadDeadline(time.Now().Add(readTimeout))
	protocolLength, err := p.in.ReadByte()
	if err != nil {
		return err
	}
	answer := make([]byte, int(protocolLength)+8+20+20)
	if _, err := io.ReadFull(p.in, answer); err != nil {
		return fmt.Errorf("peer didn't answer with a BitTorrent handshake: %v", err)
	}
	theirProtocol := answer[:protocolLength]
	theirReserved := answer[protocolLength : protocolLength+8]
	theirInfoHash := answer[protocolLength+8 : protocolLength+28]
	p.remotePeerID = answer[protocolLength+28:]
	if !bytes.Equal(theirProtocol, protocol) {
		return fmt.Errorf("peer didn't answer with a BitTorrent handshake")
	}
	if !bytes.Equal(theirInfoHash, infoHash) {
		return fmt.Errorf("peer is serving a different torrent")
	}
	p.remoteSupportsExtensions = theirReserved[5]&0x10 != 0
	return nil
}

// exchangeExtensionHandshakes waits for the peer's bitfield, then trades
// extension handshakes if the peer supports them. Afterwards we know which ID
// it wants for ut_metadata.
func (p *PeerConnection) exchangeExtensionHandshakes() error {
	for !p.sawBitfield {
		if _, err := p.nextMessage(); err != nil {
			return err
		}
	}
	if !p.remoteSupportsExtensions {
		return nil
	}
	handshake := bencodeEncode(map[string]any{"m": map[string]any{"ut_metadata": int64(ourMetadataExtensionID)}})
	if err := p.send(msgExtended, append([]byte{0}, handshake...)); err != nil {
		return err
	}
	for p.remoteMetadataID < 0 {
		if _, err := p.nextMessage(); err != nil {
			return err
		}
	}
	return nil
}

// fetchMetadata asks for the torrent's info dictionary over ut_metadata
// (BEP 9), and checks it against the info hash.
func (p *PeerConnection) fetchMetadata(infoHash []byte) (map[string]any, error) {
	if p.remoteMetadataID < 0 {
		return nil, fmt.Errorf("peer doesn't support the metadata extension")
	}
	request := bencodeEncode(map[string]any{"msg_type": int64(0), "piece": int64(0)})
	if err := p.send(msgExtended, append([]byte{byte(p.remoteMetadataID)}, request...)); err != nil {
		return nil, err
	}

	for {
		m, err := p.nextMessage()
		if err != nil {
			return nil, err
		}
		if m.id != msgExtended || len(m.payload) == 0 || m.payload[0] != ourMetadataExtensionID {
			continue
		}
		// The payload is a bencoded header, and the metadata itself follows straight after it.
		body := m.payload[1:]
		decoded, headerEnd, err := bencodeDecodePrefix(body)
		if err != nil {
			return nil, err
		}
		header, err := dictionary(decoded, "metadata header")
		if err != nil {
			return nil, err
		}
		if msgType, _ := header["msg_type"].(int64); msgType != 1 {
			return nil, fmt.Errorf("peer rejected our metadata request")
		}
		metadata := body[headerEnd:]
		if !bytes.Equal(sha1Sum(metadata), infoHash) {
			return nil, fmt.Errorf("metadata from peer doesn't match the info hash")
		}
		info, err := bencodeDecode(metadata)
		if err != nil {
			return nil, err
		}
		return dictionary(info, "metadata")
	}
}

// downloadPiece downloads one piece in 16 KiB blocks, keeping a few requests
// in flight, and checks its hash.
func (p *PeerConnection) downloadPiece(index, size int, expectedHash []byte) ([]byte, error) {
	if !p.sentInterested {
		if err := p.send(msgInterested, nil); err != nil {
			return nil, err
		}
		p.sentInterested = true
	}
	for p.choked {
		if _, err := p.nextMessage(); err != nil {
			return nil, err
		}
	}

	piece := make([]byte, size)
	blockCount := (size + blockSize - 1) / blockSize
	requested, received := 0, 0
	for received < blockCount {
		// Asking for one block at a time means a round trip per block. A few at once keeps the pipe full.
		for requested < blockCount && requested-received < maxPendingRequests {
			begin := requested * blockSize
			request := make([]byte, 12)
			binary.BigEndian.PutUint32(request[0:], uint32(index))
			binary.BigEndian.PutUint32(request[4:], uint32(begin))
			binary.BigEndian.PutUint32(request[8:], uint32(min(blockSize, size-begin)))
			if err := p.send(msgRequest, request); err != nil {
				return nil, err
			}
			requested++
		}

		m, err := p.nextMessage()
		if err != nil {
			return nil, err
		}
		if m.id == msgChoke {
			return nil, fmt.Errorf("peer choked us mid-piece")
		}
		if m.id != msgPiece || len(m.payload) < 8 {
			continue
		}
		pieceIndex := int(binary.BigEndian.Uint32(m.payload[0:]))
		begin := int(binary.BigEndian.Uint32(m.payload[4:]))
		block := m.payload[8:]
		if pieceIndex == index {
			if begin+len(block) > size {
				return nil, fmt.Errorf("peer sent a block past the end of piece %d", index)
			}
			copy(piece[begin:], block)
			received++
		}
	}

	if !bytes.Equal(sha1Sum(piece), expectedHash) {
		return nil, fmt.Errorf("piece %d failed its hash check", index)
	}
	return piece, nil
}

// nextMessage reads the next message, skipping keep-alives, and keeps track of
// the state messages (choke, unchoke, bitfield, extension handshake) along the way.
func (p *PeerConnection) nextMessage() (message, error) {
	header := make([]byte, 4)
	for {
		p.conn.SetReadDeadline(time.Now().Add(readTimeout))
		if _, err := io.ReadFull(p.in, header); err != nil {
			return message{}, err
		}
		length := binary.BigEndian.Uint32(header)
		if length == 0 {
			continue // keep-alive
		}
		body := make([]byte, length)
		// TCP may hand over a block in pieces, so read until we have it all.
		if _, err := io.ReadFull(p.in, body); err != nil {
			return message{}, err
		}
		m := message{id: body[0], payload: body[1:]}

		switch m.id {
		case msgChoke:
			p.choked = true
		case msgUnchoke:
			p.choked = false
		case msgBitfield:
			p.sawBitfield = true
		case msgExtended:
			if len(m.payload) > 0 && m.payload[0] == 0 {
				if err := p.rememberExtensionIDs(m.payload[1:]); err != nil {
					return message{}, err
				}
			}
		}
		return m, nil
	}
}

func (p *PeerConnection) rememberExtensionIDs(payload []byte) error {
	decoded, err := bencodeDecode(payload)
	if err != nil {
		return err
	}
	handshake, err := dictionary(decoded, "extension handshake")
	if err != nil {
		return err
	}
	extensions, _ := handshake["m"].(map[string]any)
	if id, ok := extensions["ut_metadata"].(int64); ok {
		p.remoteMetadataID = int(id)
	}
	return nil
}

func (p *PeerConnection) send(id byte, payload []byte) error {
	header := make([]byte, 5)
	binary.BigEndian.PutUint32(header, uint32(len(payload)+1))
	header[4] = id
	p.out.Write(header)
	p.out.Write(payload)
	return p.out.Flush()
}

func (p *PeerConnection) Close() error {
	return p.conn.Close()
}

func randomPeerID() string {
	const alphabet = "abcdefghijklmnopqrstuvwxyz0123456789"
	id := []byte("-GT0001-") // a client tag, as the common peer ID convention suggests
	for len(id) < 20 {
		n, err := rand.Int(rand.Reader, big.NewInt(int64(len(alphabet))))
		if err != nil {
			panic(err)
		}
		id = append(id, alphabet[n.Int64()])
	}
	return string(id)
}
