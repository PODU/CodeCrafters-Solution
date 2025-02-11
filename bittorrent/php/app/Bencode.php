<?php

declare(strict_types=1);

/**
 * A bencoded dictionary. PHP arrays can't tell an empty dictionary from an
 * empty list, so dictionaries get their own type. Entries are kept sorted by
 * key bytes, the order bencode requires.
 *
 * Careful: PHP turns keys like "12" into ints. Cast keys back with (string)
 * when you need the bytes.
 */
final class Dict
{
    /** @param array<int|string, mixed> $entries */
    public function __construct(public array $entries = [])
    {
        ksort($this->entries, SORT_STRING);
    }

    public function get(string $key, mixed $default = null): mixed
    {
        return array_key_exists($key, $this->entries) ? $this->entries[$key] : $default;
    }
}

/**
 * Bencode, the format torrent files and trackers use. Decoded values are:
 *   strings      -> string (raw bytes; they're often binary, like piece hashes)
 *   integers     -> int
 *   lists        -> array (a list)
 *   dictionaries -> Dict
 *
 * Dictionaries stay sorted, so re-encoding gives back the exact bytes. The
 * info hash depends on that.
 */
final class Bencode
{
    private int $position = 0;

    private function __construct(private readonly string $data)
    {
    }

    public static function decode(string $data): mixed
    {
        $decoder = new self($data);
        $value = $decoder->next();
        if ($decoder->position !== strlen($data)) {
            throw new InvalidArgumentException("trailing data after bencoded value at byte $decoder->position");
        }
        return $value;
    }

    /**
     * Decodes one value from the start, and reports where it ended. Some
     * messages have raw bytes after it.
     *
     * @return array{0: mixed, 1: int} the value and the offset just past it
     */
    public static function decodePrefix(string $data): array
    {
        $decoder = new self($data);
        $value = $decoder->next();
        return [$value, $decoder->position];
    }

    private function next(): mixed
    {
        $type = $this->peek();
        if ($type === 'i') {
            $this->position++;
            $digits = $this->readUntil('e');
            if (preg_match('/^-?\d+$/', $digits) !== 1) {
                throw new InvalidArgumentException("bad integer '$digits'");
            }
            return (int) $digits;
        }
        if ($type === 'l') {
            $this->position++;
            $list = [];
            while ($this->peek() !== 'e') {
                $list[] = $this->next();
            }
            $this->position++;
            return $list;
        }
        if ($type === 'd') {
            $this->position++;
            $entries = [];
            while ($this->peek() !== 'e') {
                $key = $this->next();
                if (!is_string($key)) {
                    throw new InvalidArgumentException('dictionary key is not a string');
                }
                $entries[$key] = $this->next();
            }
            $this->position++;
            return new Dict($entries);
        }
        if (ord($type) >= ord('0') && ord($type) <= ord('9')) {
            $digits = $this->readUntil(':');
            if (preg_match('/^\d+$/', $digits) !== 1) {
                throw new InvalidArgumentException("bad string length '$digits'");
            }
            $length = (int) $digits;
            if ($this->position + $length > strlen($this->data)) {
                throw new InvalidArgumentException('string runs past the end of the data');
            }
            $string = substr($this->data, $this->position, $length);
            $this->position += $length;
            return $string;
        }
        throw new InvalidArgumentException("unexpected byte '$type' at position $this->position");
    }

    private function peek(): string
    {
        if ($this->position >= strlen($this->data)) {
            throw new InvalidArgumentException('unexpected end of bencoded data');
        }
        return $this->data[$this->position];
    }

    private function readUntil(string $terminator): string
    {
        $end = strpos($this->data, $terminator, $this->position);
        if ($end === false) {
            throw new InvalidArgumentException('unexpected end of bencoded data');
        }
        $text = substr($this->data, $this->position, $end - $this->position);
        $this->position = $end + 1;
        return $text;
    }

    /** A PHP array with string keys is encoded as a dictionary. */
    public static function encode(mixed $value): string
    {
        if (is_string($value)) {
            return strlen($value) . ':' . $value;
        }
        if (is_int($value)) {
            return "i{$value}e";
        }
        if (is_array($value) && !array_is_list($value)) {
            $value = new Dict($value);
        }
        if (is_array($value)) {
            return 'l' . implode('', array_map(self::encode(...), $value)) . 'e';
        }
        if ($value instanceof Dict) {
            // Re-sort in case entries were changed after construction.
            $entries = $value->entries;
            ksort($entries, SORT_STRING);
            $out = 'd';
            foreach ($entries as $key => $item) {
                $out .= self::encode((string) $key) . self::encode($item);
            }
            return $out . 'e';
        }
        throw new InvalidArgumentException("can't bencode a " . get_debug_type($value));
    }
}
