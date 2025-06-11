<?php

declare(strict_types=1);

require_once __DIR__ . '/Repository.php';

/**
 * Unpacks a packfile into loose objects. A pack is "PACK", a version, an object
 * count, then the objects. Each one is either a whole object, or a delta: a
 * recipe for building it from another object in the pack.
 * See https://git-scm.com/docs/gitformat-pack
 */
final class Packfile
{
    private const TYPE_NAMES = [1 => 'commit', 2 => 'tree', 3 => 'blob', 4 => 'tag'];
    private const OFS_DELTA = 6; // the base is given as a distance back in the pack
    private const REF_DELTA = 7; // the base is given by its hash

    private int $position = 0;

    private function __construct(private readonly string $pack)
    {
    }

    /** Returns the number of objects unpacked. */
    public static function unpackInto(string $pack, Repository $repository): int
    {
        return (new self($pack))->unpack($repository);
    }

    private function unpack(Repository $repository): int
    {
        if (strlen($this->pack) < 12 || !str_starts_with($this->pack, 'PACK')) {
            throw new GitError("server didn't send a packfile");
        }
        $count = unpack('N', $this->pack, 8)[1];
        $this->position = 12;

        /** @var array<int, GitObject> $byOffset */
        $byOffset = [];
        /** @var array<string, GitObject> $byHash */
        $byHash = [];
        $pending = [];
        $store = static function (int $offset, GitObject $object) use (&$byOffset, &$byHash, $repository): void {
            $byOffset[$offset] = $object;
            $byHash[$repository->write($object->type, $object->content)] = $object;
        };

        for ($i = 0; $i < $count; $i++) {
            $offset = $this->position;
            [$type, $size] = $this->readHeader();
            if ($type === self::OFS_DELTA) {
                $baseOffset = $offset - $this->readOffsetDistance();
                $pending[] = ['offset' => $offset, 'baseOffset' => $baseOffset, 'baseHash' => null, 'delta' => $this->inflate($size)];
            } elseif ($type === self::REF_DELTA) {
                $baseHash = bin2hex(substr($this->pack, $this->position, 20));
                $this->position += 20;
                $pending[] = ['offset' => $offset, 'baseOffset' => null, 'baseHash' => $baseHash, 'delta' => $this->inflate($size)];
            } elseif (isset(self::TYPE_NAMES[$type])) {
                $store($offset, new GitObject(self::TYPE_NAMES[$type], $this->inflate($size)));
            } else {
                throw new GitError("unknown object type {$type} in pack");
            }
        }

        // A delta's base may itself be a delta, so keep going until nothing more can be resolved.
        while ($pending !== []) {
            $stillWaiting = [];
            foreach ($pending as $delta) {
                $base = $delta['baseHash'] !== null
                    ? ($byHash[$delta['baseHash']] ?? $repository->find($delta['baseHash']))
                    : ($byOffset[$delta['baseOffset']] ?? null);
                if ($base === null) {
                    $stillWaiting[] = $delta;
                    continue;
                }
                $store($delta['offset'], new GitObject($base->type, self::applyDelta($base->content, $delta['delta'])));
            }
            if (count($stillWaiting) === count($pending)) {
                throw new GitError(count($stillWaiting) . ' delta(s) in the pack have no base object');
            }
            $pending = $stillWaiting;
        }
        return $count;
    }

    private function byte(): int
    {
        if ($this->position >= strlen($this->pack)) {
            throw new GitError('pack ended in the middle of an object');
        }
        return ord($this->pack[$this->position++]);
    }

    /**
     * The type, and a size varint whose first 4 bits share a byte with the type.
     * @return array{int, int}
     */
    private function readHeader(): array
    {
        $b = $this->byte();
        $type = ($b >> 4) & 0x07;
        $size = $b & 0x0F;
        for ($shift = 4; $b & 0x80; $shift += 7) {
            $b = $this->byte();
            $size |= ($b & 0x7F) << $shift;
        }
        return [$type, $size];
    }

    /**
     * The OFS_DELTA distance has its own varint flavour: each continuation adds
     * one before shifting, so that no two encodings mean the same number.
     */
    private function readOffsetDistance(): int
    {
        $b = $this->byte();
        $distance = $b & 0x7F;
        while ($b & 0x80) {
            $b = $this->byte();
            $distance = (($distance + 1) << 7) | ($b & 0x7F);
        }
        return $distance;
    }

    /** Inflates the zlib stream at the current position, and moves past exactly the bytes it used. */
    private function inflate(int $expectedSize): string
    {
        $context = inflate_init(ZLIB_ENCODING_DEFLATE); // DEFLATE here means the zlib format, header and all
        $output = '';
        $fed = $this->position;
        // Feed the stream a slice at a time, so the rest of the pack isn't copied for every object.
        $chunk = max(4096, 2 * $expectedSize + 64);
        while (inflate_get_status($context) !== ZLIB_STREAM_END) {
            if ($fed >= strlen($this->pack)) {
                throw new GitError('pack ended in the middle of an object');
            }
            $piece = substr($this->pack, $fed, $chunk);
            $fed += strlen($piece);
            $inflated = @inflate_add($context, $piece, ZLIB_FINISH);
            if ($inflated === false) {
                throw new GitError('corrupt object in pack');
            }
            $output .= $inflated;
        }
        if (strlen($output) !== $expectedSize) {
            throw new GitError('pack object is ' . strlen($output) . " bytes, expected {$expectedSize}");
        }
        // The context counts only the input it used; zlib stopped at the end of the stream.
        $this->position += inflate_get_read_len($context);
        return $output;
    }

    /** A plain little-endian varint, as used for the two sizes at the start of a delta. */
    private static function readSize(string $delta, int &$i): int
    {
        $value = 0;
        $shift = 0;
        do {
            if ($i >= strlen($delta)) {
                throw new GitError('delta is truncated');
            }
            $b = ord($delta[$i++]);
            $value |= ($b & 0x7F) << $shift;
            $shift += 7;
        } while ($b & 0x80);
        return $value;
    }

    /**
     * A delta starts with the base's size and the result's size, then a list of
     * instructions: copy a range out of the base, or insert new bytes taken from the delta itself.
     */
    public static function applyDelta(string $base, string $delta): string
    {
        $i = 0;
        $baseSize = self::readSize($delta, $i);
        $resultSize = self::readSize($delta, $i);
        if ($baseSize !== strlen($base)) {
            throw new GitError("delta expects a base of {$baseSize} bytes, got " . strlen($base));
        }

        $result = '';
        $length = strlen($delta);
        while ($i < $length) {
            $instruction = ord($delta[$i++]);
            if ($instruction & 0x80) {
                // Copy. The low 4 bits say which offset bytes follow, the next 3 which size bytes.
                $offset = 0;
                $size = 0;
                for ($bit = 0; $bit < 4; $bit++) {
                    if ($instruction & (1 << $bit)) {
                        $offset |= ord($delta[$i++]) << (8 * $bit);
                    }
                }
                for ($bit = 0; $bit < 3; $bit++) {
                    if ($instruction & (1 << (4 + $bit))) {
                        $size |= ord($delta[$i++]) << (8 * $bit);
                    }
                }
                if ($size === 0) {
                    $size = 0x10000; // zero means 64 KiB, the one size that doesn't fit in the bits
                }
                if ($offset + $size > strlen($base)) {
                    throw new GitError('delta copies from outside its base');
                }
                $result .= substr($base, $offset, $size);
            } elseif ($instruction !== 0) {
                // Insert the next $instruction bytes of the delta as they are.
                $result .= substr($delta, $i, $instruction);
                $i += $instruction;
            } else {
                throw new GitError('delta contains a reserved zero instruction');
            }
        }
        if (strlen($result) !== $resultSize) {
            throw new GitError('delta produced ' . strlen($result) . " bytes, expected {$resultSize}");
        }
        return $result;
    }
}
