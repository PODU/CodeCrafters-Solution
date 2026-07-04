<?php
// Everything we track about one connection, plus its buffered input and output.

final class Client
{
    private static int $nextId = 1;

    public readonly int $id;
    /** @var resource|null null for internal work like replaying the AOF, where nobody's listening */
    public $socket;
    public bool $authenticated;
    public string $username = 'default';

    /** Commands waiting for EXEC. Null when we're not inside MULTI. */
    public ?array $queuedCommands = null;
    /** Set when something sent during MULTI couldn't be queued, which dooms the EXEC. */
    public bool $transactionRejected = false;
    /** Key to the version it had when WATCH was called. */
    public array $watchedVersions = [];
    /** Channel name => true, in the order we subscribed. */
    public array $channels = [];
    /** For a replica connected to us: how far into our stream it says it has got. */
    public int $acknowledgedOffset = 0;
    /** The block we're waiting on. While set, no more of our input is processed. */
    public ?Block $blocked = null;

    public string $inbuf = '';
    public int $inpos = 0;
    public string $outbuf = '';
    public bool $closed = false;

    /** @param resource|null $socket */
    public function __construct($socket, bool $authenticated)
    {
        $this->id = self::$nextId++;
        $this->socket = $socket;
        $this->authenticated = $authenticated;
    }

    public function inTransaction(): bool
    {
        return $this->queuedCommands !== null;
    }

    public function isSubscribed(): bool
    {
        return count($this->channels) > 0;
    }

    /** Queues bytes for the client and writes as much as the socket takes right now. */
    public function send(string $bytes): void
    {
        if ($this->socket === null || $this->closed) {
            return;
        }
        $this->outbuf .= $bytes;
        $this->flush();
    }

    public function flush(): void
    {
        if ($this->socket === null || $this->closed) {
            return;
        }
        while ($this->outbuf !== '') {
            $written = @fwrite($this->socket, $this->outbuf);
            if ($written === false || $written === 0) {
                // Full (or broken): the event loop retries once the socket is writable,
                // and the reading side notices a broken connection and cleans up.
                return;
            }
            $this->outbuf = (string) substr($this->outbuf, $written);
        }
    }
}
