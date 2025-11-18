<?php

declare(strict_types=1);

namespace Lox;

/** Splits source text into tokens. Bad characters are reported and skipped, so scanning always reaches the end. */
final class Scanner
{
    private const KEYWORDS = [
        'and' => TokenType::AND, 'class' => TokenType::CLASS_, 'else' => TokenType::ELSE,
        'false' => TokenType::FALSE_, 'for' => TokenType::FOR, 'fun' => TokenType::FUN,
        'if' => TokenType::IF, 'nil' => TokenType::NIL, 'or' => TokenType::OR,
        'print' => TokenType::PRINT, 'return' => TokenType::RETURN, 'super' => TokenType::SUPER,
        'this' => TokenType::THIS, 'true' => TokenType::TRUE_, 'var' => TokenType::VAR,
        'while' => TokenType::WHILE,
    ];

    private const SINGLE = [
        '(' => TokenType::LEFT_PAREN, ')' => TokenType::RIGHT_PAREN, '{' => TokenType::LEFT_BRACE,
        '}' => TokenType::RIGHT_BRACE, ',' => TokenType::COMMA, '.' => TokenType::DOT,
        '-' => TokenType::MINUS, '+' => TokenType::PLUS, ';' => TokenType::SEMICOLON, '*' => TokenType::STAR,
    ];

    /** A character that may be followed by "=": [type alone, type with "="]. */
    private const WITH_EQUAL = [
        '!' => [TokenType::BANG, TokenType::BANG_EQUAL],
        '=' => [TokenType::EQUAL, TokenType::EQUAL_EQUAL],
        '<' => [TokenType::LESS, TokenType::LESS_EQUAL],
        '>' => [TokenType::GREATER, TokenType::GREATER_EQUAL],
    ];

    /** @var list<Token> */
    private array $tokens = [];
    private int $start = 0;
    private int $current = 0;
    private int $line = 1;
    private readonly int $length;

    public function __construct(private readonly string $source, private readonly Reporter $reporter)
    {
        $this->length = strlen($source);
    }

    /** @return list<Token> */
    public function scanTokens(): array
    {
        while (!$this->isAtEnd()) {
            $this->start = $this->current;
            $this->scanToken();
        }
        $this->tokens[] = new Token(TokenType::EOF, '', null, $this->line);
        return $this->tokens;
    }

    private function scanToken(): void
    {
        $c = $this->advance();
        if (isset(self::SINGLE[$c])) {
            $this->add(self::SINGLE[$c]);
        } elseif (isset(self::WITH_EQUAL[$c])) {
            [$alone, $withEqual] = self::WITH_EQUAL[$c];
            $this->add($this->match('=') ? $withEqual : $alone);
        } elseif ($c === '/') {
            if ($this->match('/')) {
                while ($this->peek() !== "\n" && !$this->isAtEnd()) {
                    $this->advance(); // a comment runs to the end of the line
                }
            } else {
                $this->add(TokenType::SLASH);
            }
        } elseif ($c === ' ' || $c === "\r" || $c === "\t") {
            // whitespace
        } elseif ($c === "\n") {
            $this->line++;
        } elseif ($c === '"') {
            $this->string();
        } elseif (self::isDigit($c)) {
            $this->number();
        } elseif (self::isAlpha($c)) {
            $this->identifier();
        } else {
            // The source is UTF-8 bytes: report a multi-byte character whole, not byte by byte.
            if (ord($c) >= 0xC0) {
                while (!$this->isAtEnd() && (ord($this->source[$this->current]) & 0xC0) === 0x80) {
                    $this->current++;
                }
            }
            $character = substr($this->source, $this->start, $this->current - $this->start);
            $this->reporter->errorAtLine($this->line, 'Unexpected character: ' . $character);
        }
    }

    private function string(): void
    {
        while ($this->peek() !== '"' && !$this->isAtEnd()) {
            if ($this->peek() === "\n") {
                $this->line++; // strings may span lines
            }
            $this->advance();
        }
        if ($this->isAtEnd()) {
            $this->reporter->errorAtLine($this->line, 'Unterminated string.');
            return;
        }
        $this->advance(); // the closing quote
        $this->add(TokenType::STRING, substr($this->source, $this->start + 1, $this->current - $this->start - 2));
    }

    private function number(): void
    {
        while (self::isDigit($this->peek())) {
            $this->advance();
        }
        // A dot only belongs to the number if a digit follows it, so 123. is 123 then a DOT.
        if ($this->peek() === '.' && self::isDigit($this->peekNext())) {
            $this->advance();
            while (self::isDigit($this->peek())) {
                $this->advance();
            }
        }
        $this->add(TokenType::NUMBER, (float) $this->text());
    }

    private function identifier(): void
    {
        while (self::isAlpha($this->peek()) || self::isDigit($this->peek())) {
            $this->advance();
        }
        $this->add(self::KEYWORDS[$this->text()] ?? TokenType::IDENTIFIER);
    }

    private function match(string $expected): bool
    {
        if ($this->isAtEnd() || $this->source[$this->current] !== $expected) {
            return false;
        }
        $this->current++;
        return true;
    }

    private function peek(): string
    {
        return $this->isAtEnd() ? "\0" : $this->source[$this->current];
    }

    private function peekNext(): string
    {
        return $this->current + 1 >= $this->length ? "\0" : $this->source[$this->current + 1];
    }

    private function advance(): string
    {
        return $this->source[$this->current++];
    }

    private function isAtEnd(): bool
    {
        return $this->current >= $this->length;
    }

    private function text(): string
    {
        return substr($this->source, $this->start, $this->current - $this->start);
    }

    private function add(TokenType $type, float|string|null $literal = null): void
    {
        $this->tokens[] = new Token($type, $this->text(), $literal, $this->line);
    }

    private static function isDigit(string $c): bool
    {
        return $c >= '0' && $c <= '9' && strlen($c) === 1;
    }

    private static function isAlpha(string $c): bool
    {
        return ($c >= 'a' && $c <= 'z') || ($c >= 'A' && $c <= 'Z') || $c === '_';
    }
}
