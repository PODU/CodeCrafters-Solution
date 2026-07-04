<?php
// Plain string keys, plus the commands that work on any key.

final class StringCommands
{
    public function __construct(private Database $db)
    {
    }

    public function register(array &$handlers): void
    {
        $handlers['SET'] = $this->set(...);
        $handlers['GET'] = fn (Client $client, array $args): string
            => Resp::bulk($this->db->getTyped(Args::get($args, 1), 'string'));
        $handlers['DEL'] = $this->del(...);
        $handlers['INCR'] = $this->incr(...);
        $handlers['TYPE'] = fn (Client $client, array $args): string
            => Resp::simple($this->db->typeOf(Args::get($args, 1)));
        $handlers['KEYS'] = $this->keys(...);
    }

    private function set(Client $client, array $args): string
    {
        $key = Args::get($args, 1);
        $deadline = null;
        for ($i = 3; $i < count($args); $i++) {
            $option = strtoupper($args[$i]);
            if ($option === 'EX') {
                $deadline = Clock::now() + Args::parseLong(Args::get($args, ++$i)) * 1000;
            } elseif ($option === 'PX') {
                $deadline = Clock::now() + Args::parseLong(Args::get($args, ++$i));
            } else {
                throw new CommandError('ERR syntax error');
            }
        }
        $this->db->put($key, Args::get($args, 2));
        $this->db->expireAt($key, $deadline);
        return Resp::OK;
    }

    private function del(Client $client, array $args): string
    {
        if (count($args) < 2) {
            throw new WrongArgs();
        }
        $removed = 0;
        foreach (array_slice($args, 1) as $key) {
            if ($this->db->remove($key)) {
                $removed++;
            }
        }
        return Resp::integer($removed);
    }

    private function incr(Client $client, array $args): string
    {
        $key = Args::get($args, 1);
        $current = $this->db->getTyped($key, 'string');
        try {
            $value = $current === null ? 0 : Args::parseLong($current);
        } catch (NotInteger) {
            throw new CommandError('ERR value is not an integer or out of range');
        }
        if ($value === PHP_INT_MAX) {
            throw new CommandError('ERR value is not an integer or out of range');
        }
        $value++;
        $this->db->put($key, (string) $value);
        return Resp::integer($value);
    }

    private function keys(Client $client, array $args): string
    {
        $pattern = self::globToRegex(Args::get($args, 1));
        $matches = [];
        foreach ($this->db->keys() as $key) {
            if (@preg_match($pattern, $key) === 1) {
                $matches[] = $key;
            }
        }
        return Resp::bulkArray($matches);
    }

    /** Redis patterns: * for anything, ? for one char, [abc] for a set, \ to escape. */
    private static function globToRegex(string $glob): string
    {
        $regex = '';
        $n = strlen($glob);
        for ($i = 0; $i < $n; $i++) {
            $c = $glob[$i];
            if ($c === '*') {
                $regex .= '.*';
            } elseif ($c === '?') {
                $regex .= '.';
            } elseif ($c === '[') {
                $close = strpos($glob, ']', $i + 1);
                if ($close === false) {
                    $regex .= '\\[';
                } else {
                    $set = substr($glob, $i + 1, $close - $i - 1);
                    $set = str_replace(['\\', '~'], ['\\\\', '\\~'], $set);
                    $regex .= '[' . (str_starts_with($set, '^') ? '\\' . $set : $set) . ']';
                    $i = $close;
                }
            } elseif ($c === '\\') {
                if ($i + 1 < $n) {
                    $regex .= preg_quote($glob[++$i], '~');
                }
            } else {
                $regex .= preg_quote($c, '~');
            }
        }
        return '~\A' . $regex . '\z~s';
    }
}
