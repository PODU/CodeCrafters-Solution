<?php
// Streams: XADD, XRANGE and (blocking) XREAD. IDs are [millis, sequence] pairs of ints.

final class RedisStream
{
    /** @var array<int, array{0: int, 1: int, 2: string[]}> [millis, sequence, fields] */
    public array $entries = [];
    public int $lastMillis = 0;
    public int $lastSequence = 0;
}

final class StreamCommands
{
    public function __construct(private Database $db)
    {
    }

    public function register(array &$handlers): void
    {
        $handlers['XADD'] = $this->add(...);
        $handlers['XRANGE'] = $this->range(...);
        $handlers['XREAD'] = $this->read(...);
    }

    private static function compare(int $millis1, int $seq1, int $millis2, int $seq2): int
    {
        return $millis1 !== $millis2 ? $millis1 <=> $millis2 : $seq1 <=> $seq2;
    }

    private function add(Client $client, array $args): string
    {
        $key = Args::get($args, 1);
        $fields = count($args) >= 3 ? array_slice($args, 3) : [];
        if (count($fields) === 0 || count($fields) % 2 !== 0) {
            throw new WrongArgs();
        }

        $stream = $this->db->getTyped($key, RedisStream::class);
        // Work the ID out before creating anything, so a rejected XADD leaves no empty stream behind.
        [$millis, $sequence] = $stream === null
            ? self::nextId($args[2], 0, 0)
            : self::nextId($args[2], $stream->lastMillis, $stream->lastSequence);
        if ($stream === null) {
            $stream = new RedisStream();
            $this->db->put($key, $stream);
        }
        $stream->entries[] = [$millis, $sequence, $fields];
        $stream->lastMillis = $millis;
        $stream->lastSequence = $sequence;
        $this->db->touch($key);
        return Resp::bulk($millis . '-' . $sequence);
    }

    /** Handles the three ways to give an ID: 5-3, 5-* and *. */
    private static function nextId(string $requested, int $lastMillis, int $lastSequence): array
    {
        if ($requested === '*') {
            $millis = max(Clock::now(), $lastMillis);
            $id = [$millis, $millis === $lastMillis ? $lastSequence + 1 : 0];
        } else {
            $dash = strpos($requested, '-');
            $millis = self::parsePart($dash === false ? $requested : substr($requested, 0, $dash));
            $sequence = $dash === false ? '0' : substr($requested, $dash + 1);
            if ($sequence === '*') {
                // Time 0 starts at sequence 1, because 0-0 isn't a valid ID.
                $next = $millis === $lastMillis ? $lastSequence + 1 : ($millis === 0 ? 1 : 0);
                $id = [$millis, $next];
            } else {
                $id = [$millis, self::parsePart($sequence)];
            }
        }

        if (self::compare($id[0], $id[1], 0, 0) === 0) {
            throw new CommandError('ERR The ID specified in XADD must be greater than 0-0');
        }
        if (self::compare($id[0], $id[1], $lastMillis, $lastSequence) <= 0) {
            throw new CommandError('ERR The ID specified in XADD is equal or smaller than the target stream top item');
        }
        return $id;
    }

    private function range(Client $client, array $args): string
    {
        $stream = $this->db->getTyped(Args::get($args, 1), RedisStream::class);
        $start = self::parseBound(Args::get($args, 2), false);
        $end = self::parseBound(Args::get($args, 3), true);
        if ($stream === null) {
            return Resp::EMPTY_ARRAY;
        }

        $matches = [];
        foreach ($stream->entries as $entry) {
            if (self::compare($entry[0], $entry[1], $start[0], $start[1]) >= 0
                && self::compare($entry[0], $entry[1], $end[0], $end[1]) <= 0) {
                $matches[] = self::encode($entry);
            }
        }
        return Resp::arrayOf($matches);
    }

    /** XREAD [BLOCK ms] STREAMS key1 key2 ... id1 id2 ... */
    private function read(Client $client, array $args): string|Block
    {
        $blockMillis = null;
        $streamsAt = -1;
        $size = count($args);
        for ($i = 1; $i < $size && $streamsAt < 0; $i++) {
            switch (strtoupper($args[$i])) {
                case 'BLOCK':
                    $blockMillis = Args::parseLong(Args::get($args, ++$i));
                    break;
                case 'COUNT':
                    $i++; // accepted, but we always return everything
                    break;
                case 'STREAMS':
                    $streamsAt = $i;
                    break;
                default:
                    throw new CommandError('ERR syntax error');
            }
        }
        $remaining = $size - $streamsAt - 1;
        if ($streamsAt < 0 || $remaining === 0 || $remaining % 2 !== 0) {
            throw new CommandError("ERR Unbalanced 'xread' list of streams: for each stream key an ID must be specified.");
        }

        $count = intdiv($remaining, 2);
        $keys = array_slice($args, $streamsAt + 1, $count);
        $after = [];
        for ($i = 0; $i < $count; $i++) {
            $id = $args[$streamsAt + 1 + $count + $i];
            // $ means "only what arrives from now on", so pin it to today's last ID.
            if ($id === '$') {
                $stream = $this->db->getTyped($keys[$i], RedisStream::class);
                $after[] = $stream === null ? [0, 0] : [$stream->lastMillis, $stream->lastSequence];
            } else {
                $after[] = self::parseBound($id, false);
            }
        }

        if ($blockMillis === null) {
            $found = $this->newEntries($keys, $after);
            return count($found) > 0 ? Resp::arrayOf($found) : Resp::NULL_ARRAY;
        }
        return new Block(
            retry: function () use ($keys, $after): ?string {
                $found = $this->newEntries($keys, $after);
                return count($found) > 0 ? Resp::arrayOf($found) : null;
            },
            onTimeout: fn (): string => Resp::NULL_ARRAY,
            deadline: $blockMillis === 0 ? null : Clock::after($blockMillis),
        );
    }

    private function newEntries(array $keys, array $after): array
    {
        $result = [];
        foreach ($keys as $i => $key) {
            $stream = $this->db->getTyped($key, RedisStream::class);
            if ($stream === null) {
                continue;
            }
            $entries = [];
            foreach ($stream->entries as $entry) {
                if (self::compare($entry[0], $entry[1], $after[$i][0], $after[$i][1]) > 0) {
                    $entries[] = self::encode($entry);
                }
            }
            if (count($entries) > 0) {
                $result[] = Resp::arrayOf([Resp::bulk($key), Resp::arrayOf($entries)]);
            }
        }
        return $result;
    }

    /** Range ends: - and + for the very start and end, and a bare time means all of its sequences. */
    private static function parseBound(string $text, bool $isEnd): array
    {
        if ($text === '-') {
            return [0, 0];
        }
        if ($text === '+') {
            return [PHP_INT_MAX, PHP_INT_MAX];
        }
        $dash = strpos($text, '-');
        if ($dash === false) {
            return [self::parsePart($text), $isEnd ? PHP_INT_MAX : 0];
        }
        return [self::parsePart(substr($text, 0, $dash)), self::parsePart(substr($text, $dash + 1))];
    }

    private static function parsePart(string $text): int
    {
        try {
            $value = Args::parseLong($text);
            if ($value >= 0) {
                return $value;
            }
        } catch (NotInteger) {
            // falls through to the error below
        }
        throw new CommandError('ERR Invalid stream ID specified as stream command argument');
    }

    private static function encode(array $entry): string
    {
        return Resp::arrayOf([Resp::bulk($entry[0] . '-' . $entry[1]), Resp::bulkArray($entry[2])]);
    }
}
