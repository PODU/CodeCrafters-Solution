<?php
// The master's side of replication: handshakes, forwarding writes, and WAIT.

final class Replication
{
    private const REPLICATION_ID = '8371b4fb1155b71f4a04d3e1bc3e18c4a990aeeb';

    // A snapshot of an empty database, sent to every new replica. Taken from real Redis 7.2.
    private const EMPTY_SNAPSHOT_BASE64 =
        'UkVESVMwMDEx+glyZWRpcy12ZXIFNy4yLjD6CnJlZGlzLWJpdHPAQPoFY3RpbWXCbQi8ZfoIdXNlZC1tZW3CsMQQAPoIYW9mLWJhc2XAAP/wbjv+wP9aog==';

    private const GET_ACK = "*3\r\n\$8\r\nREPLCONF\r\n\$6\r\nGETACK\r\n\$1\r\n*\r\n";

    private bool $isReplica;
    /** @var array<int, Client> client id => replica connection */
    private array $replicas = [];
    /** How many bytes we've streamed to replicas since starting up. */
    private int $offset = 0;

    public function __construct(private Database $db, Config $config)
    {
        $this->isReplica = $config->replicaOf() !== null;
    }

    public function register(array &$handlers): void
    {
        $handlers['REPLCONF'] = $this->replconf(...);
        $handlers['PSYNC'] = $this->psync(...);
        $handlers['WAIT'] = $this->waitForReplicas(...);
    }

    public function info(): string
    {
        return "# Replication\r\n"
            . 'role:' . ($this->isReplica ? 'slave' : 'master') . "\r\n"
            . 'connected_slaves:' . count($this->replicas) . "\r\n"
            . 'master_replid:' . self::REPLICATION_ID . "\r\n"
            . 'master_repl_offset:' . $this->offset . "\r\n";
    }

    private function replconf(Client $client, array $args): ?string
    {
        if (strtoupper(Args::get($args, 1)) === 'ACK') {
            // A replica answering our GETACK. WAIT might be waiting for exactly this.
            $client->acknowledgedOffset = Args::parseLong(Args::get($args, 2));
            $this->db->dirty = true;
            return null;
        }
        return Resp::OK; // listening-port and capa are only informational
    }

    /** We always do a full resync: say so, then send the whole (empty) snapshot, with no \r\n after it. */
    private function psync(Client $client, array $args): string
    {
        $this->replicas[$client->id] = $client;
        $snapshot = base64_decode(self::EMPTY_SNAPSHOT_BASE64, true);
        return Resp::simple('FULLRESYNC ' . self::REPLICATION_ID . ' ' . $this->offset)
            . '$' . strlen($snapshot) . "\r\n" . $snapshot;
    }

    public function propagate(array $command): void
    {
        if (count($this->replicas) === 0) {
            return;
        }
        $encoded = Resp::bulkArray($command);
        foreach ($this->replicas as $replica) {
            $replica->send($encoded);
        }
        $this->offset += strlen($encoded);
    }

    public function forget(Client $client): void
    {
        unset($this->replicas[$client->id]);
    }

    private function caughtUp(int $target): int
    {
        $count = 0;
        foreach ($this->replicas as $replica) {
            if ($replica->acknowledgedOffset >= $target) {
                $count++;
            }
        }
        return $count;
    }

    /** WAIT numreplicas timeout: how many replicas have everything we've sent so far? */
    private function waitForReplicas(Client $client, array $args): string|Block
    {
        $wanted = Args::parseInt(Args::get($args, 1));
        $timeoutMillis = Args::parseLong(Args::get($args, 2));

        // Nothing's been written yet, so every replica is trivially up to date.
        if ($this->offset === 0 || count($this->replicas) === 0) {
            return Resp::integer(count($this->replicas));
        }

        $target = $this->offset;
        foreach ($this->replicas as $replica) {
            $replica->send(self::GET_ACK);
        }
        $this->offset += strlen(self::GET_ACK);

        return new Block(
            retry: function () use ($target, $wanted): ?string {
                $count = $this->caughtUp($target);
                return $count >= $wanted ? Resp::integer($count) : null;
            },
            onTimeout: fn (): string => Resp::integer($this->caughtUp($target)),
            deadline: $timeoutMillis === 0 ? null : Clock::after($timeoutMillis),
        );
    }

    public static function isGetAck(array $command): bool
    {
        return count($command) >= 2
            && strtoupper($command[0]) === 'REPLCONF'
            && strtoupper($command[1]) === 'GETACK';
    }
}
