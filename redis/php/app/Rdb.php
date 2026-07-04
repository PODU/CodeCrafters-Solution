<?php
// Reads RDB snapshots. Only string values are supported, which covers the
// challenge. The file layout is described at https://rdb.fnordig.de/file_format.html

final class Rdb
{
    private const METADATA = 0xFA;
    private const RESIZE_DB = 0xFB;
    private const EXPIRE_MILLIS = 0xFC;
    private const EXPIRE_SECONDS = 0xFD;
    private const SELECT_DB = 0xFE;
    private const END = 0xFF;
    private const STRING_VALUE = 0x00;

    private int $pos = 0;

    private function __construct(private string $data)
    {
    }

    /** A missing file just means we start out empty. */
    public static function loadFile(string $path, Database $db): void
    {
        if (is_file($path)) {
            $data = file_get_contents($path);
            if ($data === false) {
                throw new RuntimeException("couldn't read {$path}");
            }
            self::load($data, $db);
        }
    }

    public static function load(string $data, Database $db): void
    {
        (new self($data))->readInto($db);
    }

    private function readInto(Database $db): void
    {
        $header = $this->bytes(9);
        if (!str_starts_with($header, 'REDIS')) {
            throw new RuntimeException('not an RDB file');
        }

        $expiresAt = null;
        while ($this->pos < strlen($this->data)) {
            $opcode = $this->byte();
            switch ($opcode) {
                case self::METADATA:
                    $this->readString(); // name
                    $this->readString(); // value
                    break;
                case self::SELECT_DB:
                    $this->readLength();
                    break;
                case self::RESIZE_DB:
                    $this->readLength(); // how many keys
                    $this->readLength(); // how many of them expire
                    break;
                case self::EXPIRE_SECONDS:
                    $expiresAt = unpack('V', $this->bytes(4))[1] * 1000; // unsigned 32-bit LE
                    break;
                case self::EXPIRE_MILLIS:
                    $expiresAt = unpack('P', $this->bytes(8))[1]; // 64-bit LE
                    break;
                case self::END:
                    return; // a checksum follows, which we don't bother checking
                case self::STRING_VALUE:
                    $key = $this->readString();
                    $value = $this->readString();
                    if ($expiresAt === null || $expiresAt > Clock::now()) {
                        $db->put($key, $value);
                        $db->expireAt($key, $expiresAt);
                    }
                    $expiresAt = null;
                    break;
                default:
                    throw new RuntimeException("unsupported RDB value type {$opcode}");
            }
        }
    }

    private function byte(): int
    {
        if ($this->pos >= strlen($this->data)) {
            throw new RuntimeException('truncated RDB file');
        }
        return ord($this->data[$this->pos++]);
    }

    private function bytes(int $count): string
    {
        if ($count < 0 || $this->pos + $count > strlen($this->data)) {
            throw new RuntimeException('truncated RDB file');
        }
        $bytes = substr($this->data, $this->pos, $count);
        $this->pos += $count;
        return $bytes;
    }

    /**
     * The top two bits of the first byte say how the length is stored: 6 bits,
     * 14 bits, or a full 4 bytes. 0b11 means it's not a length at all but one of
     * the special string encodings, which readString deals with.
     */
    private function readLength(): int
    {
        $first = $this->byte();
        switch ($first >> 6) {
            case 0:
                return $first & 0x3F;
            case 1:
                return (($first & 0x3F) << 8) | $this->byte();
            case 2:
                $value = unpack('N', $this->bytes(4))[1]; // 32-bit big endian, signed like Java's getInt
                return $value >= 0x80000000 ? $value - 0x100000000 : $value;
            default:
                throw new RuntimeException('expected a length but found encoding ' . ($first & 0x3F));
        }
    }

    private function readString(): string
    {
        if ($this->pos >= strlen($this->data)) {
            throw new RuntimeException('truncated RDB file');
        }
        $first = ord($this->data[$this->pos]);
        if ($first >> 6 === 3) {
            $this->pos++;
            // Small numbers are stored as little-endian signed integers rather than text.
            switch ($first & 0x3F) {
                case 0:
                    $value = $this->byte();
                    return (string) ($value >= 0x80 ? $value - 0x100 : $value);
                case 1:
                    $value = unpack('v', $this->bytes(2))[1];
                    return (string) ($value >= 0x8000 ? $value - 0x10000 : $value);
                case 2:
                    $value = unpack('V', $this->bytes(4))[1];
                    return (string) ($value >= 0x80000000 ? $value - 0x100000000 : $value);
                default:
                    throw new RuntimeException("LZF-compressed strings aren't supported");
            }
        }
        return $this->bytes($this->readLength());
    }
}
