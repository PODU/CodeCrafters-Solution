<?php

declare(strict_types=1);

/** Command history in memory, and syncing it with a file. */
final class History
{
    /** @var list<string> */
    public array $entries = [];
    private int $saved = 0; // entries before this index are already on disk, so -a skips them

    public function add(string $line): void
    {
        $this->entries[] = $line;
    }

    public function clear(): void
    {
        $this->entries = [];
        $this->saved = 0;
    }

    /** The most recent entries, numbered from 1 over the whole history. */
    public function format(int $limit): string
    {
        $text = '';
        for ($i = max(0, count($this->entries) - $limit); $i < count($this->entries); $i++) {
            $text .= sprintf("%5d  %s\n", $i + 1, $this->entries[$i]);
        }
        return $text;
    }

    /** @throws RuntimeException with "No such file or directory" when the file is missing */
    public function readFrom(string $path): void
    {
        $data = is_file($path) ? @file_get_contents($path) : false;
        if ($data === false) {
            throw new RuntimeException(file_exists($path) ? 'Permission denied' : 'No such file or directory');
        }
        foreach (preg_split('/\r?\n/', $data) as $line) {
            if (trim($line) !== '') {
                $this->entries[] = $line;
            }
        }
    }

    public function writeTo(string $path): void
    {
        self::write($path, $this->entries, 0);
        $this->saved = count($this->entries);
    }

    public function appendUnsavedTo(string $path): void
    {
        self::write($path, array_slice($this->entries, $this->saved), FILE_APPEND);
        $this->saved = count($this->entries);
    }

    /** A missing HISTFILE just means starting with no history. */
    public function loadAtStartup(string $path): void
    {
        try {
            $this->readFrom($path);
        } catch (RuntimeException) {
            // normal on a first run; the file gets created on the way out
        }
        $this->saved = count($this->entries);
    }

    /** @param list<string> $lines */
    private static function write(string $path, array $lines, int $flags): void
    {
        $text = implode('', array_map(static fn (string $line): string => $line . "\n", $lines));
        if (@file_put_contents($path, $text, $flags) === false) {
            throw new RuntimeException(is_dir(dirname($path)) ? 'Permission denied' : 'No such file or directory');
        }
    }
}
