<?php
// Bitmaps aren't a type of their own. They're ordinary strings read and written
// one bit at a time, and bit 0 is the highest bit of the first byte.

final class BitmapCommands
{
    // Real Redis stops at 512MB strings, which is 2^32 bits.
    private const MAX_OFFSET = 4294967295;

    public function __construct(private Database $db)
    {
    }

    public function register(array &$handlers): void
    {
        $handlers['SETBIT'] = $this->setBit(...);
        $handlers['GETBIT'] = $this->getBit(...);
        $handlers['STRLEN'] = fn (Client $client, array $args): string
            => Resp::integer(strlen($this->bytesOf(Args::get($args, 1))));
        $handlers['BITCOUNT'] = $this->bitCount(...);
        $handlers['BITOP'] = $this->bitOp(...);
    }

    private function setBit(Client $client, array $args): string
    {
        $key = Args::get($args, 1);
        $offset = self::parseOffset(Args::get($args, 2));
        $bit = Args::get($args, 3);
        if ($bit !== '0' && $bit !== '1') {
            throw new CommandError('ERR bit is not an integer or out of range');
        }

        $bytes = $this->bytesOf($key);
        $index = $offset >> 3;
        if ($index >= strlen($bytes)) {
            $bytes = str_pad($bytes, $index + 1, "\0"); // new bytes come in as zeros
        }
        $mask = 0x80 >> ($offset & 7);
        $current = ord($bytes[$index]);
        $previous = ($current & $mask) !== 0 ? 1 : 0;
        $current = $bit === '1' ? ($current | $mask) : ($current & ~$mask & 0xFF);
        $bytes[$index] = chr($current);
        $this->db->put($key, $bytes);
        return Resp::integer($previous);
    }

    private function getBit(Client $client, array $args): string
    {
        $bytes = $this->bytesOf(Args::get($args, 1));
        $offset = self::parseOffset(Args::get($args, 2));
        $index = $offset >> 3;
        if ($index >= strlen($bytes)) {
            return Resp::integer(0);
        }
        return Resp::integer((ord($bytes[$index]) & (0x80 >> ($offset & 7))) !== 0 ? 1 : 0);
    }

    private function bitCount(Client $client, array $args): string
    {
        $bytes = $this->bytesOf(Args::get($args, 1));
        $length = strlen($bytes);
        $start = 0;
        $end = $length - 1;
        if (count($args) >= 4) {
            // Byte positions, inclusive, and negative ones count back from the end.
            $start = self::clamp(Args::parseLong($args[2]), $length);
            $end = min(self::clamp(Args::parseLong($args[3]), $length), $length - 1);
        }

        $count = 0;
        for ($i = $start; $i <= $end; $i++) {
            $b = ord($bytes[$i]);
            while ($b !== 0) {
                $count += $b & 1;
                $b >>= 1;
            }
        }
        return Resp::integer($count);
    }

    private function bitOp(Client $client, array $args): string
    {
        $operation = strtoupper(Args::get($args, 1));
        $destination = Args::get($args, 2);
        $sources = array_slice($args, 3);
        if (count($sources) === 0) {
            throw new WrongArgs();
        }
        if ($operation === 'NOT' && count($sources) !== 1) {
            throw new CommandError('ERR BITOP NOT must be called with a single source key.');
        }

        $inputs = [];
        $length = 0;
        foreach ($sources as $source) {
            $input = $this->bytesOf($source);
            $inputs[] = $input;
            $length = max($length, strlen($input));
        }
        $result = '';
        for ($i = 0; $i < $length; $i++) {
            // Shorter inputs act as if they were padded out with zero bytes.
            $combined = self::byteAt($inputs[0], $i);
            for ($j = 1; $j < count($inputs); $j++) {
                $b = self::byteAt($inputs[$j], $i);
                $combined = match ($operation) {
                    'AND' => $combined & $b,
                    'OR' => $combined | $b,
                    'XOR' => $combined ^ $b,
                    default => throw new CommandError('ERR syntax error'),
                };
            }
            $result .= chr(($operation === 'NOT' ? ~$combined : $combined) & 0xFF);
        }

        if ($length === 0) {
            $this->db->remove($destination);
        } else {
            $this->db->put($destination, $result);
            $this->db->expireAt($destination, null);
        }
        return Resp::integer($length);
    }

    private function bytesOf(string $key): string
    {
        $value = $this->db->getTyped($key, 'string');
        return $value ?? '';
    }

    private static function byteAt(string $bytes, int $index): int
    {
        return $index < strlen($bytes) ? ord($bytes[$index]) : 0;
    }

    private static function clamp(int $index, int $length): int
    {
        if ($index < 0) {
            $index += $length;
        }
        return max(0, min($index, 2147483647));
    }

    private static function parseOffset(string $text): int
    {
        try {
            $offset = Args::parseLong($text);
            if ($offset >= 0 && $offset <= self::MAX_OFFSET) {
                return $offset;
            }
        } catch (NotInteger) {
            // falls through to the error below
        }
        throw new CommandError('ERR bit offset is not an integer or out of range');
    }
}
