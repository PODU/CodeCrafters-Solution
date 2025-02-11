<?php

declare(strict_types=1);

/**
 * One TCP connection to one peer, speaking the BitTorrent peer protocol (BEP 3)
 * and the extension protocol (BEP 10).
 *
 * The socket is always non-blocking. Bytes come in through onReadable() and
 * go out through onWritable(), so the Downloader can drive several connections
 * from one stream_select() loop. For the commands that talk to one peer at a
 * time there are blocking helpers (open(), nextMessage(), ...) that just run a
 * small select loop on this one socket.
 */
final class PeerConnection
{
    private const PROTOCOL = 'BitTorrent protocol';
    private const BLOCK_SIZE = 16 * 1024;
    private const MAX_PENDING_REQUESTS = 5;
    private const MAX_MESSAGE_LENGTH = 1 << 24; // anything bigger is garbage, not a real message

    private const CONNECT_TIMEOUT = 10;
    private const QUIET_TIMEOUT = 30; // a peer that goes quiet this long isn't coming back

    // The ID we ask peers to use when they send us ut_metadata messages. Any value from 1 to 255 works.
    private const OUR_METADATA_EXTENSION_ID = 16;

    // Message IDs from the spec.
    private const CHOKE = 0;
    private const UNCHOKE = 1;
    private const INTERESTED = 2;
    private const BITFIELD = 5;
    private const REQUEST = 6;
    private const PIECE = 7;
    private const EXTENDED = 20;

    private static ?string $ourPeerId = null;

    /** @var resource */
    private $socket;
    private string $in = '';
    private string $out = '';
    private bool $connected = false;
    private readonly float $startedAt;
    private float $lastHeard;

    private ?string $remotePeerId = null;
    private bool $remoteSupportsExtensions = false;
    private ?int $remoteMetadataExtensionId = null;
    private bool $sawBitfield = false;
    private bool $choked = true;
    private bool $sentInterested = false;

    // The piece being downloaded, if any.
    private ?int $pieceIndex = null;
    private int $pieceSize = 0;
    private string $pieceHash = '';
    /** @var array<int, string> blocks by offset */
    private array $blocks = [];
    private int $blockCount = 0;
    private int $requested = 0;
    private int $received = 0;

    /** @param resource $socket */
    private function __construct(
        $socket,
        public readonly string $address,
        private readonly string $infoHash,
        private readonly bool $withExtensions,
    ) {
        $this->socket = $socket;
        $this->startedAt = microtime(true);
        $this->lastHeard = $this->startedAt;
    }

    /** Picked once per run. Letters and digits only, so it can go into the tracker URL as-is. */
    public static function ourPeerId(): string
    {
        if (self::$ourPeerId === null) {
            $alphabet = 'abcdefghijklmnopqrstuvwxyz0123456789';
            $id = '-PH0001-'; // a client tag, as the common peer ID convention suggests
            while (strlen($id) < 20) {
                $id .= $alphabet[random_int(0, strlen($alphabet) - 1)];
            }
            self::$ourPeerId = $id;
        }
        return self::$ourPeerId;
    }

    /**
     * Starts connecting without waiting for it. The handshake goes out as soon
     * as the socket becomes writable. With extensions on, we also say we speak BEP 10.
     */
    public static function connect(string $address, string $infoHash, bool $withExtensions): self
    {
        $errno = 0;
        $errstr = '';
        $socket = @stream_socket_client(
            'tcp://' . self::hostAndPort($address),
            $errno,
            $errstr,
            self::CONNECT_TIMEOUT,
            STREAM_CLIENT_CONNECT | STREAM_CLIENT_ASYNC_CONNECT,
        );
        if ($socket === false) {
            throw new RuntimeException("couldn't connect: $errstr");
        }
        stream_set_blocking($socket, false);
        stream_set_read_buffer($socket, 0); // so stream_select() sees every unread byte
        stream_set_write_buffer($socket, 0);
        return new self($socket, $address, $infoHash, $withExtensions);
    }

    /** Connects and does the opening handshake, blocking until it's done. */
    public static function open(string $address, string $infoHash, bool $withExtensions): self
    {
        $connection = self::connect($address, $infoHash, $withExtensions);
        try {
            while (!$connection->handshakeDone()) {
                $connection->waitForIo();
            }
            return $connection;
        } catch (Throwable $e) {
            $connection->close();
            throw $e;
        }
    }

    /** "1.2.3.4:6881" stays as it is. An IPv6 host needs brackets: "[::1]:6881". */
    private static function hostAndPort(string $address): string
    {
        $colon = strrpos($address, ':');
        if ($colon === false) {
            throw new InvalidArgumentException("peer address needs a port: $address");
        }
        $host = substr($address, 0, $colon);
        if (str_contains($host, ':') && !str_starts_with($host, '[')) {
            $host = "[$host]";
        }
        return $host . substr($address, $colon);
    }

    /** @return resource */
    public function socket()
    {
        return $this->socket;
    }

    public function wantsRead(): bool
    {
        return $this->connected;
    }

    public function wantsWrite(): bool
    {
        return !$this->connected || $this->out !== '';
    }

    /** Call when select says the socket is writable: finishes connecting, then sends what's queued. */
    public function onWritable(): void
    {
        if (!$this->connected) {
            // A failed connect also shows up as writable. Only a real connection has a remote end.
            if (@stream_socket_get_name($this->socket, true) === false) {
                throw new RuntimeException("couldn't connect");
            }
            $this->connected = true;
            $this->lastHeard = microtime(true);
            $this->sendHandshake();
        }
        $this->flush();
    }

    /** Call when select says the socket is readable: buffers whatever has arrived. */
    public function onReadable(): void
    {
        $data = @fread($this->socket, 65536);
        if ($data === false || ($data === '' && feof($this->socket))) {
            throw new RuntimeException('peer closed the connection');
        }
        if ($data !== '') {
            $this->in .= $data;
            $this->lastHeard = microtime(true);
        }
    }

    /**
     * Throws if the connection has stalled: connecting for too long, or silent
     * for too long while we're waiting on the peer. Being idle by our own
     * choice (no piece to ask for) doesn't count.
     */
    public function checkTimeout(float $now, bool $waitingOnPeer): void
    {
        if (!$this->connected) {
            if ($now - $this->startedAt > self::CONNECT_TIMEOUT) {
                throw new RuntimeException('connection timed out');
            }
        } elseif ($waitingOnPeer && $now - $this->lastHeard > self::QUIET_TIMEOUT) {
            throw new RuntimeException('peer went quiet for ' . self::QUIET_TIMEOUT . ' seconds');
        }
    }

    /** True while we need something from the peer: its handshake, or blocks of a piece. */
    public function isWaitingOnPeer(): bool
    {
        return $this->remotePeerId === null || $this->pieceIndex !== null;
    }

    /** The blocking version: waits (up to a second at a time) for this one socket, and handles what's ready. */
    private function waitForIo(): void
    {
        $read = $this->wantsRead() ? [$this->socket] : [];
        $write = $this->wantsWrite() ? [$this->socket] : [];
        $except = null;
        $ready = @stream_select($read, $write, $except, 1);
        if ($ready === false) {
            throw new RuntimeException('waiting on the socket failed');
        }
        if ($write !== []) {
            $this->onWritable();
        }
        if ($read !== []) {
            $this->onReadable();
        }
        $this->checkTimeout(microtime(true), true);
    }

    private function flush(): void
    {
        while ($this->connected && $this->out !== '') {
            $written = @fwrite($this->socket, $this->out);
            if ($written === false) {
                throw new RuntimeException("couldn't send to peer");
            }
            if ($written === 0) {
                return; // the socket's send buffer is full; select will tell us when there's room
            }
            $this->out = (string) substr($this->out, $written);
        }
    }

    public function close(): void
    {
        if (is_resource($this->socket)) {
            fclose($this->socket);
        }
    }

    private function sendHandshake(): void
    {
        $reserved = str_repeat("\0", 8);
        if ($this->withExtensions) {
            $reserved[5] = "\x10"; // bit 20 from the right says "I support the extension protocol"
        }
        $this->out .= chr(strlen(self::PROTOCOL)) . self::PROTOCOL . $reserved . $this->infoHash . self::ourPeerId();
    }

    /** Reads the peer's handshake once enough bytes have arrived. True once it's been read. */
    public function handshakeDone(): bool
    {
        if ($this->remotePeerId !== null) {
            return true;
        }
        if ($this->in === '') {
            return false;
        }
        $protocolLength = ord($this->in[0]);
        $total = 1 + $protocolLength + 8 + 20 + 20;
        if (strlen($this->in) < $total) {
            return false;
        }
        $protocol = substr($this->in, 1, $protocolLength);
        $theirReserved = substr($this->in, 1 + $protocolLength, 8);
        $theirInfoHash = substr($this->in, 9 + $protocolLength, 20);
        $peerId = substr($this->in, 29 + $protocolLength, 20);
        $this->in = (string) substr($this->in, $total);

        if ($protocol !== self::PROTOCOL) {
            throw new RuntimeException("peer didn't answer with a BitTorrent handshake");
        }
        if ($theirInfoHash !== $this->infoHash) {
            throw new RuntimeException('peer is serving a different torrent');
        }
        $this->remoteSupportsExtensions = (ord($theirReserved[5]) & 0x10) !== 0;
        $this->remotePeerId = $peerId;
        return true;
    }

    public function remotePeerId(): ?string
    {
        return $this->remotePeerId;
    }

    /** The peer's ID for ut_metadata, or null if it doesn't support it. */
    public function remoteMetadataExtensionId(): ?int
    {
        return $this->remoteMetadataExtensionId;
    }

    /**
     * Waits for the peer's bitfield, then trades extension handshakes if the
     * peer supports them. Afterwards we know which ID it wants for ut_metadata.
     */
    public function exchangeExtensionHandshakes(): void
    {
        while (!$this->sawBitfield) {
            $this->nextMessage();
        }
        if (!$this->remoteSupportsExtensions) {
            return;
        }
        $dictionary = Bencode::encode(['m' => ['ut_metadata' => self::OUR_METADATA_EXTENSION_ID]]);
        $this->send(self::EXTENDED, "\0" . $dictionary);
        while ($this->remoteMetadataExtensionId === null) {
            $this->nextMessage();
        }
    }

    /** Asks for the torrent's info dictionary over ut_metadata (BEP 9), and checks it against the info hash. */
    public function fetchMetadata(): Dict
    {
        if ($this->remoteMetadataExtensionId === null) {
            throw new RuntimeException("peer doesn't support the metadata extension");
        }
        $request = Bencode::encode(['msg_type' => 0, 'piece' => 0]);
        $this->send(self::EXTENDED, chr($this->remoteMetadataExtensionId & 0xFF) . $request);

        while (true) {
            [$id, $payload] = $this->nextMessage();
            if ($id !== self::EXTENDED || $payload === '' || ord($payload[0]) !== self::OUR_METADATA_EXTENSION_ID) {
                continue;
            }
            // The payload is a bencoded header, and the metadata itself follows straight after it.
            $body = substr($payload, 1);
            [$header, $headerEnd] = Bencode::decodePrefix($body);
            if (Torrent::dictionary($header)->get('msg_type') !== 1) {
                throw new RuntimeException('peer rejected our metadata request');
            }
            $metadata = substr($body, $headerEnd);
            if (Torrent::sha1($metadata) !== $this->infoHash) {
                throw new RuntimeException("metadata from peer doesn't match the info hash");
            }
            return Torrent::dictionary(Bencode::decode($metadata));
        }
    }

    /** @return array{0: int, 1: string} the next message, blocking until it arrives */
    private function nextMessage(): array
    {
        while (($message = $this->takeMessage()) === null) {
            $this->waitForIo();
        }
        return $message;
    }

    /** Starts on a piece. Call advancePiece() after this and after every onReadable(). */
    public function startPiece(int $index, int $size, string $expectedHash): void
    {
        if (!$this->sentInterested) {
            $this->send(self::INTERESTED, '');
            $this->sentInterested = true;
        }
        $this->pieceIndex = $index;
        $this->pieceSize = $size;
        $this->pieceHash = $expectedHash;
        $this->blocks = [];
        $this->blockCount = intdiv($size + self::BLOCK_SIZE - 1, self::BLOCK_SIZE);
        $this->requested = 0;
        $this->received = 0;
        $this->lastHeard = microtime(true); // the quiet timer starts now, not when we last heard anything
    }

    public function hasPiece(): bool
    {
        return $this->pieceIndex !== null;
    }

    /**
     * Handles every message buffered so far, keeping five block requests in
     * flight once we're unchoked. Returns the piece when it's complete and its
     * SHA-1 checks out, or null if it needs more data. Without a piece in
     * progress it just keeps track of choke state and the like.
     */
    public function advancePiece(): ?string
    {
        while (true) {
            if ($this->pieceIndex !== null && !$this->choked) {
                // Asking for one block at a time means a round trip per block. A few at once keeps the pipe full.
                while ($this->requested < $this->blockCount
                    && $this->requested - $this->received < self::MAX_PENDING_REQUESTS) {
                    $begin = $this->requested * self::BLOCK_SIZE;
                    $length = min(self::BLOCK_SIZE, $this->pieceSize - $begin);
                    $this->send(self::REQUEST, pack('NNN', $this->pieceIndex, $begin, $length));
                    $this->requested++;
                }
            }

            $message = $this->takeMessage();
            if ($message === null) {
                return null;
            }
            [$id, $payload] = $message;
            if ($this->pieceIndex === null) {
                continue;
            }
            if ($id === self::CHOKE && $this->requested > 0) {
                throw new RuntimeException('peer choked us mid-piece');
            }
            if ($id !== self::PIECE || strlen($payload) < 8) {
                continue;
            }
            ['index' => $index, 'begin' => $begin] = unpack('Nindex/Nbegin', $payload);
            if ($index !== $this->pieceIndex) {
                continue;
            }
            $block = substr($payload, 8);
            if ($begin + strlen($block) > $this->pieceSize) {
                throw new RuntimeException("peer sent a block past the end of piece $index");
            }
            $this->blocks[$begin] = $block;
            $this->received++;

            if ($this->received >= $this->blockCount) {
                ksort($this->blocks);
                $piece = implode('', $this->blocks);
                $this->pieceIndex = null;
                $this->blocks = [];
                if (Torrent::sha1($piece) !== $this->pieceHash) {
                    throw new RuntimeException("piece $index failed its hash check");
                }
                return $piece;
            }
        }
    }

    /**
     * Takes the next whole message off the input buffer, skipping keep-alives,
     * and keeps track of the state messages (choke, unchoke, bitfield,
     * extension handshake) along the way. Null if no whole message is buffered yet.
     *
     * @return array{0: int, 1: string}|null
     */
    private function takeMessage(): ?array
    {
        if (!$this->handshakeDone()) {
            return null;
        }
        while (true) {
            if (strlen($this->in) < 4) {
                return null;
            }
            $length = unpack('N', $this->in)[1];
            if ($length === 0) {
                $this->in = (string) substr($this->in, 4); // keep-alive
                continue;
            }
            if ($length > self::MAX_MESSAGE_LENGTH) {
                throw new RuntimeException("peer sent a $length-byte message");
            }
            // TCP may hand over a message in pieces, so wait until we have it all.
            if (strlen($this->in) < 4 + $length) {
                return null;
            }
            $id = ord($this->in[4]);
            $payload = (string) substr($this->in, 5, $length - 1);
            $this->in = (string) substr($this->in, 4 + $length);

            switch ($id) {
                case self::CHOKE:
                    $this->choked = true;
                    break;
                case self::UNCHOKE:
                    $this->choked = false;
                    break;
                case self::BITFIELD:
                    $this->sawBitfield = true;
                    break;
                case self::EXTENDED:
                    if ($payload !== '' && $payload[0] === "\0") {
                        $this->rememberExtensionIds($payload);
                    }
                    break;
            }
            return [$id, $payload];
        }
    }

    private function rememberExtensionIds(string $payload): void
    {
        $handshake = Torrent::dictionary(Bencode::decode(substr($payload, 1)));
        $extensions = $handshake->get('m');
        if ($extensions instanceof Dict && is_int($extensions->get('ut_metadata'))) {
            $this->remoteMetadataExtensionId = $extensions->get('ut_metadata');
        }
    }

    private function send(int $id, string $payload): void
    {
        $this->out .= pack('NC', strlen($payload) + 1, $id) . $payload;
        $this->flush();
    }
}
