<?php
// The replica's side: connect to the master, do the handshake, then apply
// whatever it sends. It runs inside the event loop, so the handshake is a small
// state machine driven by whatever bytes have arrived.

final class ReplicaLink
{
    private const AWAIT_PONG = 0;
    private const AWAIT_PORT_OK = 1;
    private const AWAIT_CAPA_OK = 2;
    private const AWAIT_FULLRESYNC = 3;
    private const AWAIT_SNAPSHOT = 4;
    private const STREAMING = 5;

    /** @var resource|null */
    public $socket = null;
    public ?Client $master = null;
    public bool $alive = false;

    private string $buffer = '';
    private int $pos = 0;
    private int $state = self::AWAIT_PONG;
    /** Bytes of commands processed from the master since the snapshot. */
    private int $processed = 0;

    public function __construct(
        private string $host,
        private int $port,
        private int $ourPort,
        private Commands $commands,
    ) {
    }

    public function connect(): void
    {
        $socket = @stream_socket_client("tcp://{$this->host}:{$this->port}", $errno, $errstr, 10.0);
        if ($socket === false) {
            echo "Lost the connection to the master: {$errstr}\n";
            return;
        }
        stream_set_blocking($socket, false);
        stream_set_read_buffer($socket, 0);
        stream_set_write_buffer($socket, 0);
        Server::setNoDelay($socket);
        $this->socket = $socket;
        $this->master = new Client($socket, true);
        $this->alive = true;
        // Each step waits for the master's answer before moving on.
        $this->send('PING');
    }

    private function send(string ...$command): void
    {
        $this->master->send(Resp::bulkArray($command));
    }

    /** Called by the event loop when the master's socket has something for us. */
    public function onReadable(): void
    {
        $eof = false;
        while (true) {
            $data = @fread($this->socket, 65536);
            if ($data === false) {
                $eof = true;
                break;
            }
            if ($data === '') {
                $eof = feof($this->socket);
                break;
            }
            $this->buffer .= $data;
            if (strlen($data) < 65536) {
                break;
            }
        }

        try {
            $this->process();
        } catch (Throwable $e) {
            echo "Lost the connection to the master: {$e->getMessage()}\n";
            $this->close();
            return;
        }
        if ($this->pos > 0) {
            $this->buffer = (string) substr($this->buffer, $this->pos);
            $this->pos = 0;
        }
        if ($eof) {
            echo "Lost the connection to the master: it closed the connection\n";
            $this->close();
        }
    }

    public function close(): void
    {
        if (!$this->alive) {
            return;
        }
        $this->alive = false;
        if ($this->master !== null) {
            $this->master->closed = true;
        }
        @fclose($this->socket);
    }

    private function process(): void
    {
        while ($this->alive) {
            if ($this->state < self::AWAIT_SNAPSHOT) {
                $line = RespParser::line($this->buffer, $this->pos);
                if ($line === null) {
                    return;
                }
                $this->pos = $line[1];
                switch ($this->state) {
                    case self::AWAIT_PONG:
                        $this->send('REPLCONF', 'listening-port', (string) $this->ourPort);
                        break;
                    case self::AWAIT_PORT_OK:
                        $this->send('REPLCONF', 'capa', 'psync2');
                        break;
                    case self::AWAIT_CAPA_OK:
                        $this->send('PSYNC', '?', '-1');
                        break;
                    default:
                        break; // +FULLRESYNC <id> <offset>
                }
                $this->state++;
                continue;
            }

            if ($this->state === self::AWAIT_SNAPSHOT) {
                // Like a bulk string, minus the trailing \r\n. The first propagated
                // commands may well be in the same packet, so keep what follows.
                if ($this->pos >= strlen($this->buffer)) {
                    return;
                }
                if ($this->buffer[$this->pos] !== '$') {
                    throw new RuntimeException("expected a snapshot but got byte " . ord($this->buffer[$this->pos]));
                }
                $header = RespParser::line($this->buffer, $this->pos + 1);
                if ($header === null) {
                    return;
                }
                if (preg_match('/\A[0-9]+\z/', $header[0]) !== 1) {
                    throw new RuntimeException("bad snapshot length '{$header[0]}'");
                }
                $length = (int) $header[0];
                if ($header[1] + $length > strlen($this->buffer)) {
                    return;
                }
                $snapshot = substr($this->buffer, $header[1], $length);
                $this->pos = $header[1] + $length;
                $this->state = self::STREAMING;
                $this->commands->loadSnapshot($snapshot);
                continue;
            }

            // From here on the master streams its writes. We apply them without replying,
            // except to GETACK, which asks how many bytes we've processed so far.
            $parsed = RespParser::parse($this->buffer, $this->pos);
            if ($parsed === null) {
                return;
            }
            [$args, $end] = $parsed;
            $size = $end - $this->pos;
            $this->pos = $end;
            if (Replication::isGetAck($args)) {
                // The answer leaves out this GETACK itself, which is still being processed.
                $this->master->send(Resp::bulkArray(['REPLCONF', 'ACK', (string) $this->processed]));
            } elseif (count($args) > 0) {
                $this->commands->executeFromMaster($this->master, $args);
            }
            $this->processed += $size;
        }
    }
}
