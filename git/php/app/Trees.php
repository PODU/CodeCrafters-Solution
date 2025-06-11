<?php

declare(strict_types=1);

require_once __DIR__ . '/Repository.php';
require_once __DIR__ . '/GitIndex.php';

/** One line of a tree: a name, its mode and the hash of what it points to. */
final class TreeEntry
{
    public function __construct(
        public readonly string $mode,
        public readonly string $name,
        public readonly string $hash,
    ) {
    }

    public function isTree(): bool
    {
        return $this->mode === Trees::DIRECTORY;
    }

    /** What ls-tree calls the object the entry points to. */
    public function type(): string
    {
        return match ($this->mode) {
            Trees::DIRECTORY => 'tree',
            Trees::SUBMODULE => 'commit',
            default => 'blob',
        };
    }
}

/** Tree objects: a directory listing of names, modes and the hashes of what they point to. */
final class Trees
{
    public const DIRECTORY = '40000';
    public const FILE = '100644';
    public const EXECUTABLE = '100755';
    public const SYMLINK = '120000';
    public const SUBMODULE = '160000';

    /**
     * Entries are "<mode> <name>\0<20 raw hash bytes>", back to back with no separators.
     * @return list<TreeEntry>
     */
    public static function parse(string $content): array
    {
        $entries = [];
        $position = 0;
        $length = strlen($content);
        while ($position < $length) {
            $space = strpos($content, ' ', $position);
            $nul = $space === false ? false : strpos($content, "\0", $space);
            if ($nul === false || $nul + 21 > $length) {
                throw new GitError('malformed tree object');
            }
            $entries[] = new TreeEntry(
                substr($content, $position, $space - $position),
                substr($content, $space + 1, $nul - $space - 1),
                bin2hex(substr($content, $nul + 1, 20)),
            );
            $position = $nul + 21;
        }
        return $entries;
    }

    /** @param list<TreeEntry> $entries */
    private static function serialize(array $entries): string
    {
        // Git sorts by name, but compares a directory as if its name ended in "/".
        // So "foo.txt" sorts before the directory "foo", because '.' comes before '/'.
        $key = static fn (TreeEntry $e): string => $e->isTree() ? $e->name . '/' : $e->name;
        usort($entries, static fn (TreeEntry $a, TreeEntry $b): int => strcmp($key($a), $key($b)));
        $out = '';
        foreach ($entries as $e) {
            $out .= "{$e->mode} {$e->name}\0" . hex2bin($e->hash);
        }
        return $out;
    }

    /**
     * Snapshots a directory as a tree, writing blobs and subtrees as it goes.
     * Returns null for a directory with nothing to store: Git can't record empty directories.
     */
    public static function write(Repository $repository, string $directory): ?string
    {
        $names = scandir($directory);
        if ($names === false) {
            throw new GitError("can't read directory {$directory}");
        }
        $entries = [];
        foreach ($names as $name) {
            if ($name === '.' || $name === '..' || $name === '.git') {
                continue;
            }
            $path = "{$directory}/{$name}";
            if (is_link($path)) {
                $entries[] = new TreeEntry(self::SYMLINK, $name, $repository->write('blob', (string) readlink($path)));
            } elseif (is_dir($path)) {
                $subtree = self::write($repository, $path);
                if ($subtree !== null) {
                    $entries[] = new TreeEntry(self::DIRECTORY, $name, $subtree);
                }
            } else {
                $content = file_get_contents($path);
                if ($content === false) {
                    throw new GitError("can't read {$path}");
                }
                // Windows has no execute bit, and git ignores it there too.
                $executable = PHP_OS_FAMILY !== 'Windows' && (fileperms($path) & 0100) !== 0;
                $entries[] = new TreeEntry($executable ? self::EXECUTABLE : self::FILE, $name, $repository->write('blob', $content));
            }
        }
        if ($entries === []) {
            return null;
        }
        return $repository->write('tree', self::serialize($entries));
    }

    /**
     * Recreates a tree's files under a directory, and records each one for the
     * index. Used by clone to check out the work tree.
     * @param list<IndexEntry> $checkedOut
     */
    public static function checkout(Repository $repository, string $treeHash, string $directory, string $prefix, array &$checkedOut): void
    {
        Repository::makeDirectory($directory);
        foreach (self::parse($repository->read($treeHash)->content) as $entry) {
            $target = "{$directory}/{$entry->name}";
            $path = $prefix . $entry->name;
            if ($entry->isTree()) {
                self::checkout($repository, $entry->hash, $target, $path . '/', $checkedOut);
            } elseif ($entry->mode === self::SUBMODULE) {
                Repository::makeDirectory($target); // a submodule: just leave an empty directory
                $checkedOut[] = new IndexEntry($path, $entry->mode, $entry->hash, 0);
            } else {
                $content = $repository->read($entry->hash)->content;
                if ($entry->mode === self::SYMLINK) {
                    if (!symlink($content, $target)) {
                        throw new GitError("can't create link {$target}");
                    }
                } else {
                    Repository::writeFile($target, $content);
                    if ($entry->mode === self::EXECUTABLE) {
                        chmod($target, 0755);
                    }
                }
                $checkedOut[] = new IndexEntry($path, $entry->mode, $entry->hash, strlen($content));
            }
        }
    }
}
