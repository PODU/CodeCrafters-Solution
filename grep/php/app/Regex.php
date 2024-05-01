<?php

declare(strict_types=1);

/** A bad pattern, reported as "grep: <message>" with exit code 2. */
final class PatternError extends Exception
{
}

/** The state of one matching attempt: the text, plus what each group captured. */
final class Attempt
{
    /** @var list<int> */
    public array $groupStart;
    /** @var list<int> */
    public array $groupEnd;
    public readonly int $length;

    /** @param list<string> $text one UTF-8 character per element */
    public function __construct(public readonly array $text, int $groupCount)
    {
        $this->length = count($text);
        $this->groupStart = array_fill(0, $groupCount + 1, -1);
        $this->groupEnd = array_fill(0, $groupCount + 1, 0);
    }
}

/**
 * One piece of a pattern. It matches what it can at $position and then calls
 * $next with the position it stopped at, to match the rest of the pattern. If
 * that fails, it tries its next option.
 */
interface Node
{
    /** @param callable(int): bool $next */
    public function match(Attempt $attempt, int $position, callable $next): bool;
}

/** Anything that consumes exactly one character. */
final class CharTest implements Node
{
    /** @param Closure(string): bool $accepts */
    public function __construct(private readonly Closure $accepts)
    {
    }

    public function match(Attempt $attempt, int $position, callable $next): bool
    {
        return $position < $attempt->length
            && ($this->accepts)($attempt->text[$position])
            && $next($position + 1);
    }
}

final class StartOfLine implements Node
{
    public function match(Attempt $attempt, int $position, callable $next): bool
    {
        return $position === 0 && $next($position);
    }
}

final class EndOfLine implements Node
{
    public function match(Attempt $attempt, int $position, callable $next): bool
    {
        return $position === $attempt->length && $next($position);
    }
}

final class Sequence implements Node
{
    /** @param list<Node> $parts */
    public function __construct(private readonly array $parts)
    {
    }

    public function match(Attempt $attempt, int $position, callable $next): bool
    {
        return $this->matchFrom(0, $attempt, $position, $next);
    }

    private function matchFrom(int $index, Attempt $attempt, int $position, callable $next): bool
    {
        if ($index === count($this->parts)) {
            return $next($position);
        }
        return $this->parts[$index]->match(
            $attempt,
            $position,
            fn (int $after): bool => $this->matchFrom($index + 1, $attempt, $after, $next),
        );
    }
}

final class Alternation implements Node
{
    /** @param list<Node> $options */
    public function __construct(private readonly array $options)
    {
    }

    public function match(Attempt $attempt, int $position, callable $next): bool
    {
        foreach ($this->options as $option) {
            if ($option->match($attempt, $position, $next)) {
                return true;
            }
        }
        return false;
    }
}

/** A (...) group, which remembers what it matched for backreferences. */
final class Group implements Node
{
    public function __construct(private readonly int $number, private readonly Node $body)
    {
    }

    public function match(Attempt $attempt, int $position, callable $next): bool
    {
        $number = $this->number;
        $previousStart = $attempt->groupStart[$number];
        $previousEnd = $attempt->groupEnd[$number];
        return $this->body->match($attempt, $position, function (int $after) use ($attempt, $number, $position, $next, $previousStart, $previousEnd): bool {
            $attempt->groupStart[$number] = $position;
            $attempt->groupEnd[$number] = $after;
            if ($next($after)) {
                return true;
            }
            // This path failed, so what it captured mustn't leak into the next one we try.
            $attempt->groupStart[$number] = $previousStart;
            $attempt->groupEnd[$number] = $previousEnd;
            return false;
        });
    }
}

/** \1, \2 and so on: the exact text a group matched earlier. */
final class Backreference implements Node
{
    public function __construct(private readonly int $number)
    {
    }

    public function match(Attempt $attempt, int $position, callable $next): bool
    {
        $start = $attempt->groupStart[$this->number];
        if ($start < 0) {
            return false; // the group hasn't matched anything yet
        }
        $length = $attempt->groupEnd[$this->number] - $start;
        if ($position + $length > $attempt->length) {
            return false;
        }
        for ($i = 0; $i < $length; $i++) {
            if ($attempt->text[$position + $i] !== $attempt->text[$start + $i]) {
                return false;
            }
        }
        return $next($position + $length);
    }
}

/** body{min,max}, greedy: take as many as possible, then give them back one at a time. */
final class Repeat implements Node
{
    public function __construct(private readonly Node $body, private readonly int $min, private readonly int $max)
    {
    }

    public function match(Attempt $attempt, int $position, callable $next): bool
    {
        return $this->matchCount(0, $attempt, $position, $next);
    }

    private function matchCount(int $count, Attempt $attempt, int $position, callable $next): bool
    {
        // A repetition that matched nothing would loop forever, so it only
        // counts while we still owe the minimum.
        if ($count < $this->max && $this->body->match(
            $attempt,
            $position,
            fn (int $after): bool => ($after !== $position || $count < $this->min)
                && $this->matchCount($count + 1, $attempt, $after, $next),
        )) {
            return true;
        }
        return $count >= $this->min && $next($position);
    }
}

/**
 * A small backtracking regex engine. It understands literals, ., \d, \w, \s,
 * [classes], ^ and $, groups with |, the quantifiers * + ? {n} {n,} {n,m},
 * and backreferences like \1. PHP's preg functions are never used.
 */
final class Regex
{
    private function __construct(private readonly Node $root, private readonly int $groupCount)
    {
    }

    /** @throws PatternError */
    public static function compile(string $pattern): self
    {
        $parser = new Parser(utf8_chars($pattern));
        $root = $parser->parseAlternation();
        if ($parser->position < $parser->length) {
            throw new PatternError('Unmatched ) or \\)');
        }
        return new self($root, $parser->groupCount);
    }

    /**
     * Finds the leftmost match that starts at or after $from, and returns
     * [start, end], or null if there's none. Among matches starting at the same
     * place, the first one the pattern reaches wins.
     *
     * @param list<string> $text
     * @return array{int, int}|null
     */
    public function find(array $text, int $from = 0): ?array
    {
        $length = count($text);
        for ($start = $from; $start <= $length; $start++) {
            $end = -1;
            $attempt = new Attempt($text, $this->groupCount);
            $found = $this->root->match($attempt, $start, function (int $position) use (&$end): bool {
                $end = $position;
                return true;
            });
            if ($found) {
                return [$start, $end];
            }
        }
        return null;
    }
}

final class Parser
{
    public int $position = 0;
    public int $groupCount = 0;
    public readonly int $length;

    /** @param list<string> $pattern */
    public function __construct(private readonly array $pattern)
    {
        $this->length = count($pattern);
    }

    /** a|b|c, up to a closing ) or the end of the pattern. */
    public function parseAlternation(): Node
    {
        $options = [$this->parseSequence()];
        while ($this->peek() === '|') {
            $this->position++;
            $options[] = $this->parseSequence();
        }
        return count($options) === 1 ? $options[0] : new Alternation($options);
    }

    private function parseSequence(): Node
    {
        $parts = [];
        while ($this->position < $this->length && $this->peek() !== '|' && $this->peek() !== ')') {
            $parts[] = $this->parseQuantifiers($this->parseAtom());
        }
        return count($parts) === 1 ? $parts[0] : new Sequence($parts);
    }

    private function parseQuantifiers(Node $atom): Node
    {
        while ($this->position < $this->length) {
            $c = $this->peek();
            if ($c === '*') {
                $atom = new Repeat($atom, 0, PHP_INT_MAX);
            } elseif ($c === '+') {
                $atom = new Repeat($atom, 1, PHP_INT_MAX);
            } elseif ($c === '?') {
                $atom = new Repeat($atom, 0, 1);
            } elseif ($c === '{') {
                $bounds = $this->parseBraces();
                if ($bounds === null) {
                    return $atom; // not a real quantifier, so the { stays an ordinary character
                }
                $atom = new Repeat($atom, $bounds[0], $bounds[1]);
                continue;
            } else {
                return $atom;
            }
            $this->position++;
        }
        return $atom;
    }

    /**
     * {n}, {n,} or {n,m}. Leaves the position alone and returns null if it's none of those.
     *
     * @return array{int, int}|null
     */
    private function parseBraces(): ?array
    {
        $cursor = $this->position + 1;
        $digits = '';
        while (is_digit($this->at($cursor))) {
            $digits .= $this->pattern[$cursor++];
        }
        if ($digits === '') {
            return null;
        }
        $min = (int) $digits;

        $max = $min;
        if ($this->at($cursor) === ',') {
            $cursor++;
            $max = PHP_INT_MAX; // {n,} has no upper limit
            $digits = '';
            while (is_digit($this->at($cursor))) {
                $digits .= $this->pattern[$cursor++];
            }
            if ($digits !== '') {
                $max = (int) $digits;
            }
        }
        if ($this->at($cursor) !== '}') {
            return null;
        }
        if ($max < $min) {
            throw new PatternError('Invalid content of \\{\\}');
        }
        $this->position = $cursor + 1;
        return [$min, $max];
    }

    private function parseAtom(): Node
    {
        $c = $this->pattern[$this->position++];
        switch ($c) {
            case '(':
                $number = ++$this->groupCount; // numbered by where the ( is, so outer groups come first
                $body = $this->parseAlternation();
                if ($this->peek() !== ')') {
                    throw new PatternError('Unmatched ( or \\(');
                }
                $this->position++;
                return new Group($number, $body);
            case '[':
                return $this->parseClass();
            case '.':
                return new CharTest(fn (string $ch): bool => $ch !== "\n");
            case '^':
                return new StartOfLine();
            case '$':
                return new EndOfLine();
            case '\\':
                if ($this->position >= $this->length) {
                    throw new PatternError('Trailing backslash');
                }
                $escaped = $this->pattern[$this->position++];
                if (is_digit($escaped) && $escaped !== '0') {
                    return new Backreference((int) $escaped);
                }
                return new CharTest(shorthand_class($escaped) ?? fn (string $ch): bool => $ch === $escaped);
            default:
                return new CharTest(fn (string $ch): bool => $ch === $c);
        }
    }

    /** [abc], [^abc], [a-z0-9_], and \d or \w inside the brackets. */
    private function parseClass(): Node
    {
        $negated = $this->peek() === '^';
        if ($negated) {
            $this->position++;
        }

        /** @var list<Closure(string): bool> $members */
        $members = [];
        $first = true;
        while (true) {
            if ($this->position >= $this->length) {
                throw new PatternError('Unmatched [, [^, [:, [., or [=');
            }
            $c = $this->pattern[$this->position++];
            if ($c === ']' && !$first) {
                break; // a ] straight after [ or [^ is just a character
            }
            $first = false;

            if ($c === '\\' && $this->position < $this->length) {
                $escaped = $this->pattern[$this->position++];
                $members[] = shorthand_class($escaped) ?? fn (string $ch): bool => $ch === $escaped;
            } elseif ($this->peek() === '-' && $this->position + 1 < $this->length && $this->pattern[$this->position + 1] !== ']') {
                $to = $this->pattern[$this->position + 1];
                $this->position += 2;
                // strcmp on UTF-8 keeps code point order, and never treats "1" and "10" as numbers.
                $members[] = fn (string $ch): bool => strcmp($ch, $c) >= 0 && strcmp($ch, $to) <= 0;
            } else {
                $members[] = fn (string $ch): bool => $ch === $c;
            }
        }

        return new CharTest(function (string $ch) use ($members, $negated): bool {
            $inClass = false;
            foreach ($members as $member) {
                if ($member($ch)) {
                    $inClass = true;
                    break;
                }
            }
            return $negated ? !$inClass : $inClass;
        });
    }

    private function at(int $index): ?string
    {
        return $this->pattern[$index] ?? null;
    }

    private function peek(): ?string
    {
        return $this->at($this->position);
    }
}

function is_digit(?string $ch): bool
{
    return $ch !== null && strlen($ch) === 1 && ord($ch) >= 0x30 && ord($ch) <= 0x39;
}

function is_word_char(string $ch): bool
{
    if (strlen($ch) !== 1) {
        return false; // a multi-byte character, which is never ASCII
    }
    $code = ord($ch);
    return $ch === '_' || is_digit($ch) || ($code >= 0x61 && $code <= 0x7A) || ($code >= 0x41 && $code <= 0x5A);
}

function is_space_char(string $ch): bool
{
    // space, tab, newline, vertical tab, form feed, return
    return $ch === ' ' || $ch === "\t" || $ch === "\n" || $ch === "\v" || $ch === "\f" || $ch === "\r";
}

/**
 * \d, \w, \s and their opposites, or null for any other letter.
 * ASCII only, like grep in the C locale: \w doesn't cover accented letters.
 *
 * @return (Closure(string): bool)|null
 */
function shorthand_class(string $letter): ?Closure
{
    return match ($letter) {
        'd' => fn (string $ch): bool => is_digit($ch),
        'D' => fn (string $ch): bool => !is_digit($ch),
        'w' => fn (string $ch): bool => is_word_char($ch),
        'W' => fn (string $ch): bool => !is_word_char($ch),
        's' => fn (string $ch): bool => is_space_char($ch),
        'S' => fn (string $ch): bool => !is_space_char($ch),
        default => null,
    };
}

/**
 * Splits UTF-8 text into characters by hand, so mbstring isn't needed. A byte
 * that doesn't start a well-formed sequence becomes a character of its own.
 *
 * @return list<string>
 */
function utf8_chars(string $text): array
{
    $chars = [];
    $length = strlen($text);
    $i = 0;
    while ($i < $length) {
        $byte = ord($text[$i]);
        $size = match (true) {
            $byte < 0x80 => 1,
            $byte < 0xC0 => 1, // a stray continuation byte
            $byte < 0xE0 => 2,
            $byte < 0xF0 => 3,
            $byte < 0xF8 => 4,
            default => 1,
        };
        if ($size > 1) {
            if ($i + $size > $length) {
                $size = 1;
            } else {
                for ($j = 1; $j < $size; $j++) {
                    if ((ord($text[$i + $j]) & 0xC0) !== 0x80) {
                        $size = 1;
                        break;
                    }
                }
            }
        }
        $chars[] = substr($text, $i, $size);
        $i += $size;
    }
    return $chars;
}
