<?php

declare(strict_types=1);

require_once __DIR__ . '/Regex.php';

final class GrepOptions
{
    public bool $onlyMatching = false;
    public bool $recursive = false;
    public string $color = 'never';
}

/** Runs a compiled pattern over stdin or files and prints what grep would. */
final class Grep
{
    private const HIGHLIGHT_START = "\033[01;31m";
    private const HIGHLIGHT_END = "\033[m";

    private readonly bool $highlight;
    private bool $anyLineMatched = false;
    private bool $anyErrors = false;

    public function __construct(private readonly Regex $regex, private readonly GrepOptions $options)
    {
        $this->highlight = $options->color === 'always'
            || ($options->color === 'auto' && self::stdoutIsTerminal());
    }

    /**
     * Returns grep's exit code: 0 if something matched, 1 if nothing did, 2 if something went wrong.
     *
     * @param list<string> $files
     */
    public function run(array $files): int
    {
        if ($files === [] && $this->options->recursive) {
            $this->searchTree('.', true);
        } elseif ($files === []) {
            $content = stream_get_contents(STDIN);
            if ($content === false) {
                $this->error('(standard input): read error');
            } else {
                $this->search($content, null);
            }
        } else {
            $showNames = count($files) > 1;
            foreach ($files as $file) {
                if (is_dir($file)) {
                    if ($this->options->recursive) {
                        $this->searchTree($file, false);
                    } else {
                        $this->error("$file: Is a directory");
                    }
                } else {
                    $this->searchFile($file, $file, $showNames);
                }
            }
        }

        fflush(STDOUT);
        if ($this->anyErrors) {
            return 2;
        }
        return $this->anyLineMatched ? 0 : 1;
    }

    /** With -r, every match gets its file's path in front, even if only one file turns up. */
    private function searchTree(string $root, bool $fromCurrentDirectory): void
    {
        // Searching "." shows paths like grep does: fruits.txt, not ./fruits.txt.
        // A trailing slash on the directory is dropped, so dir/ gives dir/fruits.txt.
        $name = $root;
        while (strlen($name) > 1 && str_ends_with($name, '/')) {
            $name = substr($name, 0, -1);
        }
        $this->walk($root, $fromCurrentDirectory ? '' : "$name/");
    }

    /** Depth first, in name order. */
    private function walk(string $directory, string $prefix): void
    {
        $entries = @scandir($directory, SCANDIR_SORT_NONE);
        if ($entries === false) {
            $this->error("$prefix: cannot read directory");
            return;
        }
        $entries = array_values(array_filter($entries, fn (string $e): bool => $e !== '.' && $e !== '..'));
        sort($entries, SORT_STRING);
        foreach ($entries as $entry) {
            $path = rtrim($directory, '/') . '/' . $entry;
            if ($directory === '/') {
                $path = '/' . $entry;
            }
            $name = $prefix . $entry;
            if (is_dir($path)) {
                $this->walk($path, "$name/");
            } elseif (is_file($path)) {
                $this->searchFile($path, $name, true);
            }
        }
    }

    private function searchFile(string $path, string $name, bool $showName): void
    {
        if (!file_exists($path)) {
            $this->error("$name: No such file or directory");
            return;
        }
        $content = @file_get_contents($path);
        if ($content === false) {
            $this->error("$name: Permission denied");
            return;
        }
        $this->search($content, $showName ? $name : null);
    }

    private function search(string $content, ?string $fileName): void
    {
        $prefix = $fileName === null ? '' : "$fileName:";
        foreach (self::splitLines($content) as $line) {
            $chars = utf8_chars($line);
            if ($this->regex->find($chars, 0) === null) {
                continue;
            }
            $this->anyLineMatched = true;

            // grep ends lines with \n everywhere, whatever the platform.
            if ($this->options->onlyMatching) {
                foreach ($this->matchesIn($chars) as [$from, $to]) {
                    fwrite(STDOUT, $prefix . $this->paint(self::slice($chars, $from, $to)) . "\n");
                }
            } elseif ($this->highlight) {
                fwrite(STDOUT, $prefix . $this->highlightMatches($chars) . "\n");
            } else {
                fwrite(STDOUT, $prefix . $line . "\n");
            }
        }
    }

    /**
     * Every non-overlapping match in the line, left to right. Empty matches are
     * skipped over, since there's nothing in them to print or colour.
     *
     * @param list<string> $chars
     * @return list<array{int, int}>
     */
    private function matchesIn(array $chars): array
    {
        $matches = [];
        $from = 0;
        $length = count($chars);
        while ($from <= $length) {
            $match = $this->regex->find($chars, $from);
            if ($match === null) {
                break;
            }
            if ($match[1] === $match[0]) {
                $from = $match[0] + 1;
            } else {
                $matches[] = $match;
                $from = $match[1];
            }
        }
        return $matches;
    }

    /** @param list<string> $chars */
    private function highlightMatches(array $chars): string
    {
        $result = '';
        $written = 0;
        foreach ($this->matchesIn($chars) as [$from, $to]) {
            $result .= self::slice($chars, $written, $from) . $this->paint(self::slice($chars, $from, $to));
            $written = $to;
        }
        return $result . self::slice($chars, $written, count($chars));
    }

    private function paint(string $text): string
    {
        return $this->highlight ? self::HIGHLIGHT_START . $text . self::HIGHLIGHT_END : $text;
    }

    /** @param list<string> $chars */
    private static function slice(array $chars, int $from, int $to): string
    {
        return implode('', array_slice($chars, $from, $to - $from));
    }

    /**
     * Lines split on \n. A newline at the very end finishes the last line rather than starting a new one.
     *
     * @return list<string>
     */
    private static function splitLines(string $content): array
    {
        $lines = [];
        $start = 0;
        while (($newline = strpos($content, "\n", $start)) !== false) {
            $lines[] = substr($content, $start, $newline - $start);
            $start = $newline + 1;
        }
        // Completely empty input still counts as one empty line, so a pattern like \d? can match it.
        if ($start < strlen($content) || $content === '') {
            $lines[] = substr($content, $start);
        }
        return $lines;
    }

    private function error(string $message): void
    {
        fflush(STDOUT);
        fwrite(STDERR, "grep: $message\n");
        $this->anyErrors = true;
    }

    /** For --color=auto: is stdout a terminal, rather than a pipe or a file? */
    private static function stdoutIsTerminal(): bool
    {
        if (function_exists('stream_isatty')) {
            return stream_isatty(STDOUT);
        }
        if (function_exists('posix_isatty')) {
            return posix_isatty(STDOUT);
        }
        return false;
    }
}
