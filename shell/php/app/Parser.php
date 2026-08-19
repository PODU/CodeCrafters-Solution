<?php

declare(strict_types=1);

final class Redirection
{
    public function __construct(public readonly int $fd, public readonly string $target, public readonly bool $append)
    {
    }
}

final class Command
{
    /** @var list<string> */
    public array $argv = [];
    /** @var list<Redirection> */
    public array $redirections = [];
}

final class ParsedLine
{
    /** @param list<Command> $commands */
    public function __construct(public readonly array $commands, public readonly bool $background)
    {
    }
}

final class ShellSyntaxError extends Exception
{
    public function __construct(public readonly string $token)
    {
        parent::__construct("syntax error near unexpected token `{$token}'");
    }
}

/**
 * Turns a line into commands: quotes, escapes, $VAR expansion and the |, & and >
 * operators, in one pass. Expansion happens here because word splitting depends on
 * the quotes around a value. Works on bytes, which is safe for UTF-8 since every
 * special character is ASCII.
 */
final class Parser
{
    private int $pos = 0;
    private string $word = '';
    private bool $inWord = false;
    private bool $plain = true; // the current word has no quotes, escapes or expansions
    /** @var list<Command> */
    private array $commands = [];
    private Command $current;
    private bool $hasContent = false;
    private bool $expectingTarget = false;
    private int $targetFd = 1;
    private bool $targetAppend = false;
    private bool $background = false;

    /** @param Closure(string): ?string $lookup */
    private function __construct(private readonly string $input, private readonly Closure $lookup)
    {
        $this->current = new Command();
    }

    /** @param Closure(string): ?string $lookup */
    public static function parse(string $line, Closure $lookup): ParsedLine
    {
        return (new self($line, $lookup))->run();
    }

    public static function isValidName(string $name): bool
    {
        return preg_match('/^[A-Za-z_][A-Za-z0-9_]*$/', $name) === 1;
    }

    private static function isSpace(string $c): bool
    {
        return $c === ' ' || $c === "\t" || $c === "\n" || $c === "\r" || $c === "\f" || $c === "\v";
    }

    private function run(): ParsedLine
    {
        $length = strlen($this->input);
        while ($this->pos < $length) {
            $c = $this->input[$this->pos];
            switch ($c) {
                case "'":
                    $this->singleQuoted();
                    break;
                case '"':
                    $this->doubleQuoted();
                    break;
                case '\\':
                    $this->escape();
                    break;
                case '$':
                    $this->expansion(false);
                    break;
                case '|':
                    $this->pipe();
                    break;
                case '&':
                    $this->ampersand();
                    break;
                case '>':
                    $this->redirection();
                    break;
                case '~':
                    $this->tilde();
                    break;
                default:
                    if (self::isSpace($c)) {
                        $this->endWord();
                    } else {
                        $this->startWord();
                        $this->word .= $c;
                    }
                    $this->pos++;
            }
        }

        $this->endWord();
        if ($this->expectingTarget) {
            throw new ShellSyntaxError('newline');
        }
        if ($this->hasContent) {
            $this->endCommand();
        } elseif ($this->commands !== []) {
            throw new ShellSyntaxError('newline'); // the line ended right after a |
        }
        return new ParsedLine($this->commands, $this->background);
    }

    private function singleQuoted(): void
    {
        $this->startQuotedWord();
        $close = strpos($this->input, "'", $this->pos + 1);
        $end = $close === false ? strlen($this->input) : $close;
        $this->word .= substr($this->input, $this->pos + 1, $end - $this->pos - 1);
        $this->pos = $end + 1;
    }

    private function doubleQuoted(): void
    {
        $this->startQuotedWord();
        $this->pos++;
        $length = strlen($this->input);
        while ($this->pos < $length && $this->input[$this->pos] !== '"') {
            $c = $this->input[$this->pos];
            if ($c === '\\' && $this->pos + 1 < $length && str_contains("\"\\\$`\n", $this->input[$this->pos + 1])) {
                $this->word .= $this->input[$this->pos + 1];
                $this->pos += 2;
            } elseif ($c === '$') {
                $this->expansion(true);
            } else {
                $this->word .= $c;
                $this->pos++;
            }
        }
        $this->pos++;
    }

    private function escape(): void
    {
        $this->startQuotedWord();
        if ($this->pos + 1 < strlen($this->input)) {
            $this->word .= $this->input[$this->pos + 1];
        }
        $this->pos += 2;
    }

    /** $NAME and ${NAME}. Anything else starting with $ is just a dollar sign. */
    private function expansion(bool $quoted): void
    {
        $length = strlen($this->input);
        if ($this->pos + 1 < $length && $this->input[$this->pos + 1] === '{') {
            $start = $this->pos + 2;
            $close = strpos($this->input, '}', $start);
            $end = $close === false ? -1 : $close;
            $next = $end + 1;
        } else {
            $start = $end = $this->pos + 1;
            while ($end < $length && preg_match('/[A-Za-z0-9_]/', $this->input[$end]) === 1) {
                $end++;
            }
            $next = $end;
        }

        if ($end < 0 || !self::isValidName(substr($this->input, $start, $end - $start))) {
            if (!$quoted) {
                $this->startWord();
            }
            $this->word .= '$';
            $this->pos++;
            return;
        }

        $value = ($this->lookup)(substr($this->input, $start, $end - $start));
        $this->pos = $next;
        $this->plain = false;
        $this->hasContent = true;
        if ($value === null) {
            return; // an unset name adds nothing, not even an empty word
        }
        if ($quoted) {
            $this->word .= $value;
            return;
        }
        foreach (str_split($value) as $c) { // unquoted values are split into words
            if ($c === '') {
                continue;
            }
            if (self::isSpace($c)) {
                $this->endWord();
            } else {
                $this->startWord();
                $this->word .= $c;
            }
        }
        $this->plain = false;
    }

    private function pipe(): void
    {
        $this->endWord();
        if ($this->expectingTarget || !$this->hasContent) {
            throw new ShellSyntaxError('|');
        }
        $this->endCommand();
        $this->pos++;
    }

    private function ampersand(): void
    {
        $this->endWord();
        // There's no && or mid-line &, so the only legal place is the very end.
        if ($this->expectingTarget || !$this->hasContent || trim(substr($this->input, $this->pos + 1)) !== '') {
            throw new ShellSyntaxError('&');
        }
        $this->background = true;
        $this->pos = strlen($this->input);
    }

    private function redirection(): void
    {
        $fd = 1;
        // The 2 in `cmd 2> file` arrives as an ordinary word, so claim it here.
        // `cmd "2"> file` and `cmd a2> file` stay as normal arguments.
        if ($this->inWord && $this->plain && ($this->word === '1' || $this->word === '2')) {
            $fd = (int) $this->word;
            $this->word = '';
            $this->inWord = false;
        }
        $this->endWord();
        if ($this->expectingTarget) {
            throw new ShellSyntaxError('>');
        }
        $append = ($this->input[$this->pos + 1] ?? '') === '>';
        $this->pos += $append ? 2 : 1;
        $this->expectingTarget = true;
        $this->targetFd = $fd;
        $this->targetAppend = $append;
        $this->hasContent = true;
    }

    private function tilde(): void
    {
        $next = $this->input[$this->pos + 1] ?? '';
        $standsAlone = $next === '' || $next === '/' || self::isSpace($next);
        $home = ($this->lookup)('HOME');
        if (!$this->inWord && $standsAlone && $home !== null) {
            $this->startQuotedWord();
            $this->word .= $home;
        } else {
            $this->startWord();
            $this->word .= '~';
        }
        $this->pos++;
    }

    private function startWord(): void
    {
        if (!$this->inWord) {
            $this->inWord = true;
            $this->plain = true;
        }
        $this->hasContent = true;
    }

    private function startQuotedWord(): void
    {
        $this->startWord();
        $this->plain = false;
    }

    private function endWord(): void
    {
        if (!$this->inWord) {
            return;
        }
        if ($this->expectingTarget) {
            $this->current->redirections[] = new Redirection($this->targetFd, $this->word, $this->targetAppend);
            $this->expectingTarget = false;
        } else {
            $this->current->argv[] = $this->word;
        }
        $this->word = '';
        $this->inWord = false;
    }

    private function endCommand(): void
    {
        $this->commands[] = $this->current;
        $this->current = new Command();
        $this->hasContent = false;
    }
}
