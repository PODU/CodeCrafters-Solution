<?php

declare(strict_types=1);

/** A failure that ends the program the way git does: "fatal: ..." and exit 128. */
final class GitError extends RuntimeException
{
}

final class GitObject
{
    public function __construct(
        public readonly string $type,
        public readonly string $content,
    ) {
    }
}

/**
 * The .git directory, and the object database inside it. Every object is stored
 * as its own zlib-compressed file, named after the SHA-1 of "<type> <size>\0<content>".
 */
final class Repository
{
    public readonly string $gitDir;

    public function __construct(public readonly string $workTree)
    {
        $this->gitDir = $workTree . '/.git';
    }

    public function init(string $branch = 'main'): void
    {
        foreach (['objects', 'refs/heads', 'refs/tags'] as $dir) {
            self::makeDirectory("{$this->gitDir}/{$dir}");
        }
        self::writeFile("{$this->gitDir}/HEAD", "ref: refs/heads/{$branch}\n");
    }

    /** The hash an object would get, without storing it. */
    public static function hash(string $type, string $content): string
    {
        return sha1(self::withHeader($type, $content));
    }

    /** Stores an object, if it isn't already there, and returns its hash in hex. */
    public function write(string $type, string $content): string
    {
        $stored = self::withHeader($type, $content);
        $hash = sha1($stored);
        $path = $this->objectPath($hash);
        if (!file_exists($path)) {
            $dir = dirname($path);
            self::makeDirectory($dir);
            // Write somewhere else first and move it into place, so a crash can't leave half an object behind.
            $temporary = tempnam($dir, 'tmp_obj_');
            if ($temporary === false) {
                throw new GitError("can't create a temporary file in {$dir}");
            }
            self::writeFile($temporary, gzcompress($stored));
            if (!rename($temporary, $path)) {
                throw new GitError("can't create {$path}");
            }
        }
        return $hash;
    }

    /** Returns null if there's no such object. */
    public function find(string $hash): ?GitObject
    {
        $path = $this->objectPath($hash);
        if (strlen($hash) < 3 || !is_file($path)) {
            return null;
        }
        $stored = @gzuncompress((string) file_get_contents($path));
        $nul = $stored === false ? false : strpos($stored, "\0");
        if ($nul === false) {
            throw new GitError("object {$hash} is corrupt");
        }
        $type = explode(' ', substr($stored, 0, $nul), 2)[0];
        return new GitObject($type, substr($stored, $nul + 1));
    }

    public function read(string $hash): GitObject
    {
        return $this->find($hash) ?? throw new GitError("Not a valid object name {$hash}");
    }

    public function writeRef(string $name, string $hash): void
    {
        $ref = "{$this->gitDir}/{$name}";
        self::makeDirectory(dirname($ref));
        self::writeFile($ref, "{$hash}\n");
    }

    public static function makeDirectory(string $dir): void
    {
        if (!is_dir($dir) && !mkdir($dir, 0777, true) && !is_dir($dir)) {
            throw new GitError("can't create {$dir}");
        }
    }

    public static function writeFile(string $path, string $data): void
    {
        if (file_put_contents($path, $data) !== strlen($data)) {
            throw new GitError("can't write {$path}");
        }
    }

    private static function withHeader(string $type, string $content): string
    {
        return $type . ' ' . strlen($content) . "\0" . $content;
    }

    private function objectPath(string $hash): string
    {
        // The first two hex digits become a directory, so no one directory ends up with millions of files.
        return "{$this->gitDir}/objects/" . substr($hash, 0, 2) . '/' . substr($hash, 2);
    }
}
