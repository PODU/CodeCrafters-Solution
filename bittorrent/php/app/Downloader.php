<?php

declare(strict_types=1);

/**
 * Downloads pieces from several peers at once. Pieces sit in a shared queue
 * and each peer takes the next one whenever it's free. If a peer fails, its
 * piece goes back in the queue for another peer, and that peer is dropped.
 *
 * PHP has no handy threads, so "at once" means one stream_select() loop over
 * up to five non-blocking sockets. Each PeerConnection keeps its own state, so
 * the loop only has to hand it bytes and pieces.
 */
final class Downloader
{
    private const MAX_PEERS = 5;
    private const TICK_MICROSECONDS = 200_000; // how often we look for stalled peers when nothing happens

    /** @param list<string> $peers */
    public function __construct(
        private readonly Torrent $torrent,
        private readonly array $peers,
        private readonly bool $withExtensions,
    ) {
    }

    public function downloadPiece(int $index, string $output): void
    {
        if ($index < 0 || $index >= count($this->torrent->pieceHashes)) {
            throw new InvalidArgumentException("there's no piece $index; the torrent has " . count($this->torrent->pieceHashes));
        }
        $this->download([$index], $output, 0);
    }

    public function downloadAll(string $output): void
    {
        $this->download(array_keys($this->torrent->pieceHashes), $output, -1);
    }

    /**
     * Writes each piece to the file as soon as it arrives. offsetOverride 0 puts
     * everything at the start, for single-piece downloads. -1 puts each piece at
     * its real place in the file.
     *
     * @param list<int> $pieces
     */
    private function download(array $pieces, string $output, int $offsetOverride): void
    {
        if ($this->peers === []) {
            throw new RuntimeException("the tracker didn't give us any peers");
        }

        $queue = $pieces;
        $remaining = count($pieces);
        $file = @fopen($output, 'wb');
        if ($file === false) {
            throw new RuntimeException("can't open $output for writing");
        }

        /** @var array<int, PeerConnection> $connections */
        $connections = [];
        /** @var array<int, int> $assigned piece index each connection is working on, by connection key */
        $assigned = [];

        $giveUp = function (int $key, string $address, Throwable $e) use (&$connections, &$assigned, &$queue): void {
            if (isset($assigned[$key])) {
                array_unshift($queue, $assigned[$key]); // someone else can have a go
                unset($assigned[$key]);
            }
            if (isset($connections[$key])) {
                $connections[$key]->close();
                unset($connections[$key]);
            }
            fwrite(STDERR, "Giving up on peer $address: {$e->getMessage()}\n");
        };

        try {
            foreach (array_slice($this->peers, 0, self::MAX_PEERS) as $key => $address) {
                try {
                    $connections[$key] = PeerConnection::connect($address, $this->torrent->infoHash, $this->withExtensions);
                } catch (Throwable $e) {
                    $giveUp($key, $address, $e);
                }
            }

            while ($remaining > 0 && $connections !== []) {
                // Free peers take the next piece off the queue.
                foreach ($connections as $key => $connection) {
                    if ($queue === [] || isset($assigned[$key]) || $connection->remotePeerId() === null) {
                        continue;
                    }
                    $index = array_shift($queue);
                    $assigned[$key] = $index;
                    try {
                        $connection->startPiece($index, $this->torrent->sizeOfPiece($index), $this->torrent->pieceHashes[$index]);
                        $this->advance($connection, $key, $assigned, $remaining, $file, $offsetOverride);
                    } catch (Throwable $e) {
                        $giveUp($key, $connection->address, $e);
                    }
                }
                if ($remaining === 0 || $connections === []) {
                    break;
                }

                $read = [];
                $write = [];
                foreach ($connections as $key => $connection) {
                    if ($connection->wantsRead()) {
                        $read[$key] = $connection->socket();
                    }
                    if ($connection->wantsWrite()) {
                        $write[$key] = $connection->socket();
                    }
                }
                $except = null;
                if (@stream_select($read, $write, $except, 0, self::TICK_MICROSECONDS) === false) {
                    $read = [];
                    $write = []; // interrupted by a signal, most likely; just go round again
                }

                $now = microtime(true);
                foreach ($connections as $key => $connection) {
                    try {
                        if (isset($write[$key])) {
                            $connection->onWritable();
                        }
                        if (isset($read[$key])) {
                            $connection->onReadable();
                        }
                        if ($connection->handshakeDone()) {
                            $this->advance($connection, $key, $assigned, $remaining, $file, $offsetOverride);
                        }
                        $connection->checkTimeout($now, $connection->isWaitingOnPeer());
                    } catch (Throwable $e) {
                        $giveUp($key, $connection->address, $e);
                    }
                }
            }
        } finally {
            foreach ($connections as $connection) {
                $connection->close();
            }
            fclose($file);
        }

        if ($remaining > 0) {
            throw new RuntimeException("every peer failed with $remaining piece(s) still missing");
        }
    }

    /**
     * Lets a connection work through what it has buffered. If that finishes
     * its piece, the piece goes into the file.
     *
     * @param array<int, int> $assigned
     * @param resource $file
     */
    private function advance(PeerConnection $connection, int $key, array &$assigned, int &$remaining, $file, int $offsetOverride): void
    {
        $piece = $connection->advancePiece();
        if ($piece === null) {
            return;
        }
        $index = $assigned[$key];
        $offset = $offsetOverride >= 0 ? $offsetOverride : $index * $this->torrent->pieceLength;
        if (fseek($file, $offset) !== 0 || fwrite($file, $piece) !== strlen($piece)) {
            throw new RuntimeException("couldn't write piece $index to the output file");
        }
        unset($assigned[$key]);
        $remaining--;
    }
}
