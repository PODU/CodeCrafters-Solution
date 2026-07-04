<?php
// Sorted sets: ZADD, ZRANK, ZRANGE, ZCARD, ZSCORE and ZREM.

final class SortedSetCommands
{
    public function __construct(private Database $db)
    {
    }

    public function register(array &$handlers): void
    {
        $handlers['ZADD'] = $this->add(...);
        $handlers['ZRANK'] = function (Client $client, array $args): string {
            $set = $this->set(Args::get($args, 1));
            $rank = $set === null ? null : $set->rank(Args::get($args, 2));
            return $rank === null ? Resp::NULL_BULK : Resp::integer($rank);
        };
        $handlers['ZRANGE'] = $this->range(...);
        $handlers['ZCARD'] = function (Client $client, array $args): string {
            $set = $this->set(Args::get($args, 1));
            return Resp::integer($set === null ? 0 : $set->size());
        };
        $handlers['ZSCORE'] = function (Client $client, array $args): string {
            $set = $this->set(Args::get($args, 1));
            $score = $set === null ? null : $set->score(Args::get($args, 2));
            return Resp::bulk($score === null ? null : Numbers::formatNumber($score));
        };
        $handlers['ZREM'] = $this->remove(...);
    }

    private function set(string $key): ?SortedSet
    {
        return $this->db->getTyped($key, SortedSet::class);
    }

    private function add(Client $client, array $args): string
    {
        $key = Args::get($args, 1);
        $pairs = array_slice($args, 2);
        if (count($pairs) === 0 || count($pairs) % 2 !== 0) {
            throw new WrongArgs();
        }

        // Parse every score first so a bad one leaves the set untouched.
        $scores = [];
        for ($i = 0; $i < intdiv(count($pairs), 2); $i++) {
            $scores[] = self::parseScore($pairs[$i * 2]);
        }

        $set = $this->set($key);
        if ($set === null) {
            $set = new SortedSet();
            $this->db->put($key, $set);
        }
        $added = 0;
        foreach ($scores as $i => $score) {
            if ($set->add($pairs[$i * 2 + 1], $score)) {
                $added++;
            }
        }
        $this->db->touch($key);
        return Resp::integer($added);
    }

    private function range(Client $client, array $args): string
    {
        $set = $this->set(Args::get($args, 1));
        if ($set === null) {
            return Resp::EMPTY_ARRAY;
        }
        $bounds = ListCommands::resolveRange(
            Args::parseLong(Args::get($args, 2)),
            Args::parseLong(Args::get($args, 3)),
            $set->size(),
        );
        return $bounds === null ? Resp::EMPTY_ARRAY : Resp::bulkArray($set->range($bounds[0], $bounds[1]));
    }

    private function remove(Client $client, array $args): string
    {
        $key = Args::get($args, 1);
        $set = $this->set($key);
        if ($set === null) {
            return Resp::integer(0);
        }
        $removed = 0;
        foreach (array_slice($args, 2) as $member) {
            if ($set->remove($member)) {
                $removed++;
            }
        }
        if ($set->size() === 0) {
            $this->db->remove($key);
        } elseif ($removed > 0) {
            $this->db->touch($key);
        }
        return Resp::integer($removed);
    }

    private static function parseScore(string $text): float
    {
        switch (strtolower($text)) {
            case 'inf':
            case '+inf':
                return INF;
            case '-inf':
                return -INF;
            default:
                $score = Args::parseDouble($text);
                if ($score !== null && !is_nan($score)) {
                    return $score;
                }
                throw new CommandError('ERR value is not a valid float');
        }
    }
}
