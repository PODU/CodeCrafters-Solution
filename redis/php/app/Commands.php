<?php
// Routes each command to its handler, after the checks that apply to all of
// them: auth, subscribed mode and transactions. Also owns the clients that are
// blocked, and wakes them after every change.

final class Commands
{
    /** These change data, so they get copied to replicas and the AOF. */
    private const WRITES = [
        'SET' => true, 'DEL' => true, 'INCR' => true, 'RPUSH' => true, 'LPUSH' => true, 'LPOP' => true,
        'XADD' => true, 'ZADD' => true, 'ZREM' => true, 'GEOADD' => true, 'SETBIT' => true, 'BITOP' => true,
    ];

    private const ALLOWED_WHILE_SUBSCRIBED = [
        'SUBSCRIBE' => true, 'UNSUBSCRIBE' => true, 'PSUBSCRIBE' => true, 'PUNSUBSCRIBE' => true,
        'PING' => true, 'QUIT' => true, 'RESET' => true,
    ];

    public readonly Acl $acl;
    public readonly Replication $replication;
    private PubSub $pubSub;
    /** @var array<string, Closure> name => fn(Client, array): string|Block|null */
    private array $handlers = [];
    private ?Aof $aof = null;
    // While replaying the AOF, writes must not be appended to it all over again.
    private bool $replaying = false;
    /** @var array<int, Block> blocks still waiting, oldest first */
    private array $blocked = [];
    /** @var Client[] clients whose block ended, so the server should carry on with their input */
    public array $resumable = [];

    public function __construct(public readonly Database $db, public readonly Config $config)
    {
        $this->acl = new Acl();
        $this->pubSub = new PubSub();
        $this->replication = new Replication($db, $config);
        $recordWrite = function (array $command): void {
            $this->recordWrite($command);
        };

        (new ServerCommands($config, $this->replication))->register($this->handlers);
        (new StringCommands($db))->register($this->handlers);
        (new BitmapCommands($db))->register($this->handlers);
        (new ListCommands($db, $recordWrite))->register($this->handlers);
        (new StreamCommands($db))->register($this->handlers);
        (new SortedSetCommands($db))->register($this->handlers);
        (new GeoCommands($db))->register($this->handlers);
        $this->pubSub->register($this->handlers);
        $this->acl->register($this->handlers);
        $this->replication->register($this->handlers);
    }

    /** Loads the AOF when it's switched on, and the RDB snapshot otherwise. */
    public function restorePersistedData(): void
    {
        if ($this->config->appendOnly()) {
            $replayer = new Client(null, true);
            $this->replaying = true;
            try {
                $this->aof = Aof::open($this->config, function (array $command) use ($replayer): void {
                    $this->execute($replayer, $command, false);
                });
            } finally {
                $this->replaying = false;
            }
        } else {
            $path = $this->config->get('dir') . '/' . $this->config->get('dbfilename');
            try {
                Rdb::loadFile($path, $this->db);
            } catch (Throwable $e) {
                echo "Couldn't load {$path}: {$e->getMessage()}\n";
            }
        }
    }

    public function loadSnapshot(string $snapshot): void
    {
        Rdb::load($snapshot, $this->db);
    }

    /** The reply to send, null for none, or a Block when the client has to wait. */
    public function handle(Client $client, array $args): string|Block|null
    {
        $name = strtoupper($args[0]);

        if (!$client->authenticated && $name !== 'AUTH') {
            return Resp::error('NOAUTH Authentication required.');
        }
        if ($client->isSubscribed() && !isset(self::ALLOWED_WHILE_SUBSCRIBED[$name])) {
            return Resp::error("ERR Can't execute '" . strtolower($args[0])
                . "': only (P|S)SUBSCRIBE / (P|S)UNSUBSCRIBE / PING / QUIT / RESET are allowed in this context");
        }

        switch ($name) {
            case 'MULTI':
                if ($client->inTransaction()) {
                    return Resp::error('ERR MULTI calls can not be nested');
                }
                $client->queuedCommands = [];
                $client->transactionRejected = false;
                return Resp::OK;
            case 'EXEC':
                return $this->exec($client);
            case 'DISCARD':
                if (!$client->inTransaction()) {
                    return Resp::error('ERR DISCARD without MULTI');
                }
                $client->queuedCommands = null;
                $client->watchedVersions = [];
                return Resp::OK;
            case 'WATCH':
                return $this->watch($client, $args);
            case 'UNWATCH':
                $client->watchedVersions = [];
                return Resp::OK;
            default:
                break;
        }

        if ($client->inTransaction()) {
            if (!isset($this->handlers[$name])) {
                // Redis refuses the whole transaction once a command in it can't even be queued.
                $client->transactionRejected = true;
                return Resp::error("ERR unknown command '{$args[0]}'");
            }
            $client->queuedCommands[] = $args;
            return Resp::simple('QUEUED');
        }
        return $this->execute($client, $args, true);
    }

    /** Commands from our master: no auth, no transactions, and no replies. */
    public function executeFromMaster(Client $master, array $args): void
    {
        $this->execute($master, $args, false);
        $this->serveBlocked();
    }

    public function disconnected(Client $client): void
    {
        $this->pubSub->unsubscribeAll($client);
        $this->replication->forget($client);
        if ($client->blocked !== null) {
            $this->end($client->blocked);
        }
        $this->serveBlocked();
    }

    private function watch(Client $client, array $args): string
    {
        if ($client->inTransaction()) {
            return Resp::error('ERR WATCH inside MULTI is not allowed');
        }
        if (count($args) < 2) {
            return Resp::error("ERR wrong number of arguments for 'watch' command");
        }
        foreach (array_slice($args, 1) as $key) {
            $client->watchedVersions[$key] = $this->db->version($key);
        }
        return Resp::OK;
    }

    private function exec(Client $client): string
    {
        if (!$client->inTransaction()) {
            return Resp::error('ERR EXEC without MULTI');
        }
        $queued = $client->queuedCommands;
        $client->queuedCommands = null;
        if ($client->transactionRejected) {
            $client->watchedVersions = [];
            return Resp::error('EXECABORT Transaction discarded because of previous errors.');
        }

        // Any change to a watched key since WATCH, even setting it back to the
        // same value, means the transaction was built on stale data.
        $stale = false;
        foreach ($client->watchedVersions as $key => $version) {
            if ($this->db->version((string) $key) !== $version) {
                $stale = true;
            }
        }
        $client->watchedVersions = [];
        if ($stale) {
            return Resp::NULL_ARRAY;
        }

        $replies = [];
        foreach ($queued as $command) {
            $reply = $this->execute($client, $command, false);
            $replies[] = is_string($reply) ? $reply : Resp::NULL_BULK;
        }
        return Resp::arrayOf($replies);
    }

    /** Runs a single command. Blocking ones only get to block when $canBlock is set. */
    private function execute(Client $client, array $args, bool $canBlock): string|Block|null
    {
        $name = strtoupper($args[0]);
        $handler = $this->handlers[$name] ?? null;
        if ($handler === null) {
            return Resp::error("ERR unknown command '{$args[0]}'");
        }

        try {
            $reply = $handler($client, $args);
        } catch (CommandError $e) {
            return Resp::error($e->getMessage());
        } catch (WrongArgs) {
            return Resp::error("ERR wrong number of arguments for '" . strtolower($name) . "' command");
        } catch (NotInteger) {
            return Resp::error('ERR value is not an integer or out of range');
        }

        if ($reply instanceof Block) {
            $reply = $this->settle($reply, $canBlock);
            if ($reply instanceof Block) {
                return $reply;
            }
        }
        if (isset(self::WRITES[$name]) && !Resp::isError($reply)) {
            $this->recordWrite($args);
        }
        return $reply;
    }

    /** The block's answer if it has one already (or can't wait), otherwise the block itself. */
    private function settle(Block $block, bool $canBlock): string|Block
    {
        $reply = $block->attempt();
        if ($reply !== null) {
            $block->cleanup();
            return $reply;
        }
        if (!$canBlock || ($block->deadline !== null && Clock::now() >= $block->deadline)) {
            $block->cleanup();
            return $block->timeoutReply();
        }
        return $block;
    }

    /** Parks the client until its block can answer or times out. */
    public function block(Client $client, Block $block): void
    {
        $block->client = $client;
        $client->blocked = $block;
        $this->blocked[spl_object_id($block)] = $block;
    }

    /** The earliest deadline of any waiting block, or null when none of them has one. */
    public function nextDeadline(): ?int
    {
        $next = null;
        foreach ($this->blocked as $block) {
            if ($block->deadline !== null && ($next === null || $block->deadline < $next)) {
                $next = $block->deadline;
            }
        }
        return $next;
    }

    /** Ends every block whose deadline has passed. */
    public function expireBlocks(): void
    {
        $now = Clock::now();
        $expired = false;
        foreach ($this->blocked as $block) {
            if ($block->active && $block->deadline !== null && $block->deadline <= $now) {
                $reply = $block->attempt();
                $this->finish($block, $reply ?? $block->timeoutReply());
                $expired = true;
            }
        }
        if ($expired) {
            $this->serveBlocked();
        }
    }

    /** Stops a block without replying. */
    private function end(Block $block): void
    {
        $block->active = false;
        unset($this->blocked[spl_object_id($block)]);
        $block->cleanup();
        if ($block->client !== null) {
            $block->client->blocked = null;
        }
    }

    private function finish(Block $block, ?string $reply): void
    {
        $this->end($block);
        $client = $block->client;
        if ($client === null) {
            return;
        }
        if ($reply !== null) {
            $client->send($reply);
        }
        // Carry on with whatever the client sent while it was waiting.
        $this->resumable[] = $client;
    }

    /** After a change, lets each waiting client (longest waiting first) check whether it can go now. */
    public function serveBlocked(): void
    {
        while ($this->db->dirty) {
            $this->db->dirty = false;
            foreach ($this->blocked as $block) {
                if (!$block->active) {
                    continue;
                }
                $reply = $block->attempt();
                if ($reply !== null) {
                    $this->finish($block, $reply);
                }
            }
        }
    }

    /** Hands a write to the AOF and to any replicas. */
    private function recordWrite(array $command): void
    {
        if ($this->replaying) {
            return;
        }
        if ($this->aof !== null) {
            $this->aof->append($command);
        }
        $this->replication->propagate($command);
    }
}
