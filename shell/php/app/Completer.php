<?php

declare(strict_types=1);

/**
 * What TAB should do. If $replacement is set it replaces line[wordStart, cursor);
 * otherwise $choices lists what the user could pick from (empty when nothing matched).
 * Positions are byte offsets.
 */
final class Completion
{
    /** @param list<string> $choices */
    public function __construct(public readonly int $wordStart, public readonly ?string $replacement, public readonly array $choices)
    {
    }
}

/** Works out which word the cursor is on, reading quotes and escapes on the way. */
final class WordUnderCursor
{
    /** @var list<string> */
    public array $earlier = [];
    public string $text = '';
    public int $start = 0;
    public bool $afterRedirection = false;

    public function __construct(string $beforeCursor)
    {
        $current = '';
        $quote = '';
        $length = strlen($beforeCursor);
        for ($i = 0; $i < $length; $i++) {
            $c = $beforeCursor[$i];
            $next = $beforeCursor[$i + 1] ?? null;
            if ($quote === "'") {
                if ($c === "'") {
                    $quote = '';
                } else {
                    $current .= $c;
                }
            } elseif ($quote === '"') {
                if ($c === '"') {
                    $quote = '';
                } elseif ($c === '\\' && $next !== null && str_contains('"\\$`', $next)) {
                    $current .= $next;
                    $i++;
                } else {
                    $current .= $c;
                }
            } elseif ($c === "'" || $c === '"') {
                $quote = $c;
            } elseif ($c === '\\' && $next !== null) {
                $current .= $next;
                $i++;
            } elseif (ctype_space($c)) {
                $this->finishWord($current, $i + 1);
            } elseif ($c === '|' || $c === '&') {
                $this->finishWord($current, $i + 1);
                $this->earlier = []; // a new command starts here
                $this->afterRedirection = false;
            } elseif ($c === '>') {
                $this->finishWord($current, $i + 1);
                $this->afterRedirection = true;
            } else {
                $current .= $c;
            }
        }
        $this->text = $current;
    }

    private function finishWord(string &$current, int $nextStart): void
    {
        if ($current !== '') {
            if (!$this->afterRedirection) {
                $this->earlier[] = $current;
            }
            $this->afterRedirection = false;
            $current = '';
        }
        $this->start = $nextStart;
    }

    public function inCommandPosition(): bool
    {
        return $this->earlier === [] && !$this->afterRedirection;
    }

    public function command(): string
    {
        return $this->earlier[0] ?? '';
    }

    public function previous(): string
    {
        return $this->earlier === [] ? '' : $this->earlier[count($this->earlier) - 1];
    }
}

/** Decides what pressing TAB should do. Showing the result is the line editor's job. */
final class Completer
{
    private const CHARS_TO_ESCAPE = " \t'\"\\\$&|<>;()*?#`!";

    public function __construct(private readonly Shell $shell)
    {
    }

    public function complete(string $line, int $cursor): Completion
    {
        $word = new WordUnderCursor(substr($line, 0, $cursor));
        if ($word->inCommandPosition() && !str_contains($word->text, '/')) {
            $candidates = [];
            foreach (PathSearch::startingWith($word->text) as $name) {
                $candidates[$name] = false;
            }
            foreach (Builtins::NAMES as $name) {
                if (str_starts_with($name, $word->text)) {
                    $candidates[$name] = false;
                }
            }
            return self::choose($word, '', $candidates, true);
        }
        $script = $word->afterRedirection ? null : ($this->shell->completionScripts[$word->command()] ?? null);
        if ($script !== null && !$word->inCommandPosition()) {
            $candidates = [];
            foreach ($this->runScript($script, $word, $line, $cursor) as $candidate) {
                if (trim($candidate) !== '') {
                    $candidates[$candidate] = false;
                }
            }
            // Scripts answer with exact text, so it goes in as is.
            return self::choose($word, '', $candidates, false);
        }
        return $this->completeFilename($word);
    }

    private function completeFilename(WordUnderCursor $word): Completion
    {
        $slash = strrpos($word->text, '/');
        $directoryPart = $slash === false ? '' : substr($word->text, 0, $slash + 1);
        $prefix = $slash === false ? $word->text : substr($word->text, $slash + 1);
        $home = $this->shell->variable('HOME');
        $directory = str_starts_with($directoryPart, '~/') && $home !== null
            ? $home . '/' . substr($directoryPart, 2)
            : $this->shell->resolve($directoryPart === '' ? '.' : $directoryPart);
        $candidates = [];
        $entries = is_dir($directory) ? @scandir($directory) : false;
        foreach ($entries === false ? [] : $entries as $entry) {
            if ($entry !== '.' && $entry !== '..' && str_starts_with($entry, $prefix)) {
                $candidates[$entry] = is_dir($directory . '/' . $entry);
            }
        }
        return self::choose($word, $directoryPart, $candidates, true);
    }

    /** @return list<string> */
    private function runScript(string $script, WordUnderCursor $word, string $line, int $cursor): array
    {
        // bash's calling convention: the command, the word being completed and the word
        // before it. For `git <TAB>` the word before it is `git` itself.
        $env = getenv();
        $env['COMP_LINE'] = $line;
        $env['COMP_POINT'] = (string) $cursor; // the cursor is already a byte offset
        $spec = [0 => ['file', '/dev/null', 'r'], 1 => ['pipe', 'w'], 2 => ['file', '/dev/null', 'w']];
        $process = @proc_open([$script, $word->command(), $word->text, $word->previous()], $spec, $pipes, $this->shell->cwd, $env);
        if ($process === false) {
            return []; // a broken script is the same as having no suggestions
        }
        $output = (string) stream_get_contents($pipes[1]);
        fclose($pipes[1]);
        proc_close($process);
        return preg_split('/\r?\n/', $output) ?: [];
    }

    /**
     * One match is completed in full, several are completed as far as they agree, and
     * otherwise the user has a choice to make. $candidates maps name => is a directory.
     *
     * @param array<array-key, bool> $candidates
     */
    private static function choose(WordUnderCursor $word, string $directoryPart, array $candidates, bool $escape): Completion
    {
        $names = array_map('strval', array_keys($candidates));
        sort($names, SORT_STRING);
        if ($names === []) {
            return new Completion($word->start, null, []);
        }
        if (count($names) === 1) {
            $ending = $candidates[$names[0]] ? '/' : ' ';
            return new Completion($word->start, self::render($directoryPart . $names[0], $escape) . $ending, []);
        }
        $typed = substr($word->text, strlen($directoryPart));
        $common = self::commonPrefix($names[0], $names[count($names) - 1]);
        if (strlen($common) > strlen($typed) && str_starts_with($common, $typed)) {
            return new Completion($word->start, self::render($directoryPart . $common, $escape), []);
        }
        $choices = array_map(static fn (string $n): string => $candidates[$n] ? "{$n}/" : $n, $names);
        return new Completion($word->start, null, $choices);
    }

    // In sorted order the first and last names differ the most, so what they share,
    // everything in between shares too.
    private static function commonPrefix(string $first, string $last): string
    {
        $length = 0;
        $max = min(strlen($first), strlen($last));
        while ($length < $max && $first[$length] === $last[$length]) {
            $length++;
        }
        return substr($first, 0, $length);
    }

    private static function render(string $text, bool $escape): string
    {
        if (!$escape) {
            return $text;
        }
        $escaped = '';
        foreach (str_split($text) as $c) {
            $escaped .= (str_contains(self::CHARS_TO_ESCAPE, $c) && $c !== '' ? '\\' : '') . $c;
        }
        return $escaped;
    }
}
