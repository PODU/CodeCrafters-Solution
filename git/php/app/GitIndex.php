<?php

declare(strict_types=1);

require_once __DIR__ . '/Repository.php';

/** One checked-out file. The path uses "/" separators and is relative to the work tree. */
final class IndexEntry
{
    public function __construct(
        public readonly string $path,
        public readonly string $mode,
        public readonly string $hash,
        public readonly int $size,
    ) {
    }
}

/**
 * Writes .git/index, the staging area, after a checkout. Without it, real git
 * thinks every file was deleted. Format: https://git-scm.com/docs/index-format (version 2).
 */
final class GitIndex
{
    /** @param list<IndexEntry> $entries */
    public static function write(Repository $repository, array $entries): void
    {
        usort($entries, static fn (IndexEntry $a, IndexEntry $b): int => strcmp($a->path, $b->path));
        $out = 'DIRC' . pack('NN', 2, count($entries));
        foreach ($entries as $entry) {
            $nameLength = strlen($entry->path);
            // ctime, mtime, device, inode are left at zero. Git sees the stat data
            // doesn't match, checks the contents instead, and fills it in.
            $out .= str_repeat("\0", 24);
            $out .= pack('NNNN', octdec($entry->mode), 0, 0, $entry->size & 0xFFFFFFFF); // mode, uid, gid, size
            $out .= hex2bin($entry->hash);
            $out .= pack('n', min($nameLength, 0xFFF));
            $out .= $entry->path;
            // Each entry is NUL-padded to a multiple of 8 bytes, with at least one NUL.
            $out .= str_repeat("\0", 8 - (62 + $nameLength) % 8);
        }
        $out .= sha1($out, true); // the file ends with a checksum of everything before it
        Repository::writeFile("{$repository->gitDir}/index", $out);
    }
}
