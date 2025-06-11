<?php

declare(strict_types=1);

require_once __DIR__ . '/Repository.php';

/**
 * Git's pkt-line framing: four hex digits giving the length (including those
 * four digits), then the data. "0000" is a flush packet that marks the end of
 * a section, and it carries no data.
 */
final class PktLines
{
    public const FLUSH = '0000';

    private int $position = 0;

    public function __construct(private readonly string $data)
    {
    }

    public function hasMore(): bool
    {
        return $this->position + 4 <= strlen($this->data);
    }

    /** The next line's data, or null for a flush packet. */
    public function next(): ?string
    {
        $digits = substr($this->data, $this->position, 4);
        if (!ctype_xdigit($digits)) {
            throw new GitError("malformed pkt-line at byte {$this->position}");
        }
        $length = hexdec($digits);
        if ($length === 0) {
            $this->position += 4;
            return null;
        }
        if ($length < 4 || $this->position + $length > strlen($this->data)) {
            throw new GitError("malformed pkt-line at byte {$this->position}");
        }
        $line = substr($this->data, $this->position + 4, $length - 4);
        $this->position += $length;
        return $line;
    }

    /** Whatever comes after the lines read so far. The packfile, after the upload-pack NAK. */
    public function rest(): string
    {
        return substr($this->data, $this->position);
    }

    public static function line(string $text): string
    {
        return sprintf('%04x', strlen($text) + 4) . $text;
    }
}
