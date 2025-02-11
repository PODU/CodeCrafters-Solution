<?php

declare(strict_types=1);

/** What we need to know about a single-file torrent, whether it came from a .torrent file or a magnet link. */
final class Torrent
{
    /** @param list<string> $pieceHashes 20-byte SHA-1 hashes, one per piece */
    public function __construct(
        public readonly string $trackerUrl,
        public readonly string $infoHash,
        public readonly int $length,
        public readonly int $pieceLength,
        public readonly array $pieceHashes,
    ) {
    }

    public static function fromFile(string $path): self
    {
        $contents = @file_get_contents($path);
        if ($contents === false) {
            throw new RuntimeException("can't read $path");
        }
        $metainfo = self::dictionary(Bencode::decode($contents));
        $announce = $metainfo->get('announce');
        if (!is_string($announce)) {
            throw new InvalidArgumentException('torrent has no announce URL');
        }
        $info = self::dictionary($metainfo->get('info'));
        // The info hash is the SHA-1 of the info dictionary exactly as bencoded.
        return self::fromInfo($announce, $info, self::sha1(Bencode::encode($info)));
    }

    /** For magnet links, where the info dictionary arrives from a peer instead of a file. */
    public static function fromInfo(string $trackerUrl, Dict $info, string $infoHash): self
    {
        $pieces = $info->get('pieces');
        $length = $info->get('length');
        $pieceLength = $info->get('piece length');
        if (!is_string($pieces) || !is_int($length) || !is_int($pieceLength) || $pieceLength <= 0) {
            throw new InvalidArgumentException('info dictionary is missing pieces, length or piece length (only single-file torrents are supported)');
        }
        return new self($trackerUrl, $infoHash, $length, $pieceLength, str_split($pieces, 20));
    }

    /** Every piece is pieceLength long except the last, which gets whatever is left over. */
    public function sizeOfPiece(int $index): int
    {
        return min($this->pieceLength, $this->length - $index * $this->pieceLength);
    }

    public function describe(): string
    {
        $text = "Tracker URL: $this->trackerUrl\n"
            . "Length: $this->length\n"
            . 'Info Hash: ' . bin2hex($this->infoHash) . "\n"
            . "Piece Length: $this->pieceLength\n"
            . 'Piece Hashes:';
        foreach ($this->pieceHashes as $hash) {
            $text .= "\n" . bin2hex($hash);
        }
        return $text;
    }

    public static function dictionary(mixed $value): Dict
    {
        if (!$value instanceof Dict) {
            throw new InvalidArgumentException('expected a bencoded dictionary, got ' . get_debug_type($value));
        }
        return $value;
    }

    public static function sha1(string $data): string
    {
        return hash('sha1', $data, true);
    }
}
