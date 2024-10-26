package main

import (
	"fmt"
	"os"
	"sync"
	"sync/atomic"
	"time"
)

const maxPeers = 5

// Downloader downloads pieces from several peers at once. Pieces sit in a
// shared queue and each peer gets its own goroutine that takes the next one.
// If a peer fails, its piece goes back in the queue for another peer, and that
// peer is dropped.
type Downloader struct {
	torrent        *Torrent
	peers          []string
	withExtensions bool
}

// pieceQueue is a deque of piece indexes shared by every worker.
type pieceQueue struct {
	mu      sync.Mutex
	indexes []int
}

func (q *pieceQueue) poll() (int, bool) {
	q.mu.Lock()
	defer q.mu.Unlock()
	if len(q.indexes) == 0 {
		return 0, false
	}
	index := q.indexes[0]
	q.indexes = q.indexes[1:]
	return index, true
}

func (q *pieceQueue) addFirst(index int) {
	q.mu.Lock()
	defer q.mu.Unlock()
	q.indexes = append([]int{index}, q.indexes...)
}

func (d *Downloader) downloadPiece(index int, output string) error {
	if index < 0 || index >= len(d.torrent.PieceHashes) {
		return fmt.Errorf("piece %d doesn't exist (the torrent has %d)", index, len(d.torrent.PieceHashes))
	}
	return d.download([]int{index}, output, 0)
}

func (d *Downloader) downloadAll(output string) error {
	all := make([]int, len(d.torrent.PieceHashes))
	for i := range all {
		all[i] = i
	}
	return d.download(all, output, -1)
}

// download writes each piece to the file as soon as it arrives. offsetOverride
// 0 puts everything at the start, for single-piece downloads. -1 puts each
// piece at its real place in the file.
func (d *Downloader) download(pieces []int, output string, offsetOverride int64) error {
	if len(d.peers) == 0 {
		return fmt.Errorf("the tracker didn't give us any peers")
	}

	queue := &pieceQueue{indexes: append([]int(nil), pieces...)}
	var remaining atomic.Int64
	remaining.Store(int64(len(pieces)))

	file, err := os.OpenFile(output, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o644)
	if err != nil {
		return err
	}
	var workers sync.WaitGroup
	for _, peer := range d.peers[:min(maxPeers, len(d.peers))] {
		workers.Add(1)
		go func() {
			defer workers.Done()
			if err := d.work(peer, queue, &remaining, file, offsetOverride); err != nil {
				fmt.Fprintf(os.Stderr, "Giving up on peer %s: %v\n", peer, err)
			}
		}()
	}
	workers.Wait()
	if err := file.Close(); err != nil {
		return err
	}

	if left := remaining.Load(); left > 0 {
		return fmt.Errorf("every peer failed with %d piece(s) still missing", left)
	}
	return nil
}

func (d *Downloader) work(peer string, queue *pieceQueue, remaining *atomic.Int64, file *os.File, offsetOverride int64) error {
	connection, err := openPeer(peer, d.torrent.InfoHash, d.withExtensions)
	if err != nil {
		return err
	}
	defer connection.Close()

	for remaining.Load() > 0 {
		// Poll rather than block, so we notice when other workers have finished everything.
		index, ok := queue.poll()
		if !ok {
			time.Sleep(200 * time.Millisecond)
			continue
		}
		piece, err := connection.downloadPiece(index, d.torrent.sizeOfPiece(index), d.torrent.PieceHashes[index])
		if err == nil {
			offset := offsetOverride
			if offset < 0 {
				offset = int64(index) * int64(d.torrent.PieceLength)
			}
			_, err = file.WriteAt(piece, offset) // positional writes are safe from several goroutines
		}
		if err != nil {
			queue.addFirst(index) // someone else can have a go
			return err
		}
		remaining.Add(-1)
	}
	return nil
}
