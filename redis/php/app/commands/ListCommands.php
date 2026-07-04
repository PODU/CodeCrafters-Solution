<?php
// Lists, including blocking BLPOP.

final class ListCommands
{
    /**
     * Clients blocked in BLPOP, per key, in the order they started waiting.
     * Whoever has waited longest gets the next element.
     * @var array<string, int[]> key => tickets
     */
    private array $waiting = [];
    private int $nextTicket = 1;

    /** @param Closure $writeLog fn(array $command): void, hands a write to the AOF and replicas */
    public function __construct(private Database $db, private Closure $writeLog)
    {
    }

    public function register(array &$handlers): void
    {
        $handlers['RPUSH'] = fn (Client $client, array $args): string => $this->push($args, false);
        $handlers['LPUSH'] = fn (Client $client, array $args): string => $this->push($args, true);
        $handlers['LRANGE'] = $this->range(...);
        $handlers['LLEN'] = function (Client $client, array $args): string {
            $list = $this->listAt(Args::get($args, 1));
            return Resp::integer($list === null ? 0 : count($list->items));
        };
        $handlers['LPOP'] = $this->pop(...);
        $handlers['BLPOP'] = $this->blockingPop(...);
    }

    /**
     * Turns Redis-style inclusive start and stop indexes, where negative values
     * count back from the end, into real ones. Null means the range is empty.
     */
    public static function resolveRange(int $start, int $stop, int $length): ?array
    {
        if ($start < 0) {
            $start = max(0, $length + $start);
        }
        if ($stop < 0) {
            $stop = $length + $stop;
        }
        $stop = min($stop, $length - 1);
        if ($start >= $length || $start > $stop) {
            return null;
        }
        return [$start, $stop];
    }

    private function push(array $args, bool $atFront): string
    {
        $key = Args::get($args, 1);
        $values = array_slice($args, 2);
        if (count($values) === 0) {
            throw new WrongArgs();
        }

        $list = $this->listAt($key);
        if ($list === null) {
            $list = new RedisList();
            $this->db->put($key, $list);
        }
        foreach ($values as $value) {
            if ($atFront) {
                array_unshift($list->items, $value); // so LPUSH a b c gives c b a, like Redis
            } else {
                $list->items[] = $value;
            }
        }
        $this->db->touch($key);
        return Resp::integer(count($list->items));
    }

    private function range(Client $client, array $args): string
    {
        $list = $this->listAt(Args::get($args, 1));
        if ($list === null) {
            return Resp::EMPTY_ARRAY;
        }
        $bounds = self::resolveRange(
            Args::parseLong(Args::get($args, 2)),
            Args::parseLong(Args::get($args, 3)),
            count($list->items),
        );
        if ($bounds === null) {
            return Resp::EMPTY_ARRAY;
        }
        return Resp::bulkArray(array_slice($list->items, $bounds[0], $bounds[1] - $bounds[0] + 1));
    }

    private function pop(Client $client, array $args): string
    {
        $key = Args::get($args, 1);
        $list = $this->listAt($key);
        if (count($args) < 3) {
            return Resp::bulk($list === null ? null : $this->removeFirst($key, $list, 1)[0]);
        }

        $count = Args::parseInt($args[2]);
        if ($count < 0) {
            throw new CommandError('ERR value is out of range, must be positive');
        }
        return $list === null ? Resp::NULL_ARRAY : Resp::bulkArray($this->removeFirst($key, $list, $count));
    }

    private function blockingPop(Client $client, array $args): Block
    {
        if (count($args) < 3) {
            throw new WrongArgs();
        }
        $keys = array_slice($args, 1, count($args) - 2);
        $seconds = Args::parseDouble($args[count($args) - 1]);
        if ($seconds === null) {
            throw new CommandError('ERR timeout is not a float or out of range');
        }
        if ($seconds < 0) {
            throw new CommandError('ERR timeout is negative');
        }

        $ticket = $this->nextTicket++;
        foreach ($keys as $key) {
            $this->waiting[$key][] = $ticket;
        }
        if (is_nan($seconds)) {
            $deadline = Clock::now();
        } elseif ($seconds == 0 || $seconds * 1000 > 9.0e15) {
            $deadline = null; // forever
        } else {
            $deadline = Clock::now() + (int) ceil($seconds * 1000);
        }

        return new Block(
            retry: function () use ($keys, $ticket): ?string {
                foreach ($keys as $key) {
                    $list = $this->listAt($key);
                    if ($list !== null && ($this->waiting[$key][0] ?? null) === $ticket) {
                        $value = $this->removeFirst($key, $list, 1)[0];
                        // Replicas and the AOF need a plain pop. Replaying a BLPOP could block them.
                        ($this->writeLog)(['LPOP', $key]);
                        return Resp::bulkArray([$key, $value]);
                    }
                }
                return null;
            },
            onTimeout: fn (): string => Resp::NULL_ARRAY,
            deadline: $deadline,
            cleanup: function () use ($keys, $ticket): void {
                foreach ($keys as $key) {
                    if (!isset($this->waiting[$key])) {
                        continue;
                    }
                    // One occurrence per mention, so BLPOP a a 0 cleans up both.
                    $at = array_search($ticket, $this->waiting[$key], true);
                    if ($at !== false) {
                        array_splice($this->waiting[$key], $at, 1);
                    }
                    if (count($this->waiting[$key]) === 0) {
                        unset($this->waiting[$key]);
                    }
                }
                // The next client in line may be able to go now.
                $this->db->dirty = true;
            },
        );
    }

    /** @return string[] up to $count elements taken off the front */
    private function removeFirst(string $key, RedisList $list, int $count): array
    {
        $taken = array_splice($list->items, 0, min($count, count($list->items)));
        if (count($list->items) === 0) {
            $this->db->remove($key); // Redis never keeps an empty list around
        } else {
            $this->db->touch($key);
        }
        return $taken;
    }

    private function listAt(string $key): ?RedisList
    {
        return $this->db->getTyped($key, RedisList::class);
    }
}
