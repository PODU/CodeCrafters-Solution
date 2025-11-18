<?php

declare(strict_types=1);

namespace Lox;

/** Backed by the name tokenize prints; CLASS, TRUE and FALSE can't be case names themselves. */
enum TokenType: string
{
    // Punctuation
    case LEFT_PAREN = 'LEFT_PAREN';
    case RIGHT_PAREN = 'RIGHT_PAREN';
    case LEFT_BRACE = 'LEFT_BRACE';
    case RIGHT_BRACE = 'RIGHT_BRACE';
    case COMMA = 'COMMA';
    case DOT = 'DOT';
    case MINUS = 'MINUS';
    case PLUS = 'PLUS';
    case SEMICOLON = 'SEMICOLON';
    case SLASH = 'SLASH';
    case STAR = 'STAR';

    // Operators that might be one or two characters
    case BANG = 'BANG';
    case BANG_EQUAL = 'BANG_EQUAL';
    case EQUAL = 'EQUAL';
    case EQUAL_EQUAL = 'EQUAL_EQUAL';
    case GREATER = 'GREATER';
    case GREATER_EQUAL = 'GREATER_EQUAL';
    case LESS = 'LESS';
    case LESS_EQUAL = 'LESS_EQUAL';

    // Literals
    case IDENTIFIER = 'IDENTIFIER';
    case STRING = 'STRING';
    case NUMBER = 'NUMBER';

    // Keywords
    case AND = 'AND';
    case CLASS_ = 'CLASS';
    case ELSE = 'ELSE';
    case FALSE_ = 'FALSE';
    case FUN = 'FUN';
    case FOR = 'FOR';
    case IF = 'IF';
    case NIL = 'NIL';
    case OR = 'OR';
    case PRINT = 'PRINT';
    case RETURN = 'RETURN';
    case SUPER = 'SUPER';
    case THIS = 'THIS';
    case TRUE_ = 'TRUE';
    case VAR = 'VAR';
    case WHILE = 'WHILE';

    case EOF = 'EOF';
}

/** $literal holds the value of NUMBER (float) and STRING (string) tokens, and is null otherwise. */
final class Token
{
    public function __construct(
        public readonly TokenType $type,
        public readonly string $lexeme,
        public readonly float|string|null $literal,
        public readonly int $line,
    ) {
    }
}

/** An error while the program runs. The token gives the line number for the report. */
final class LoxRuntimeError extends \Exception
{
    public function __construct(public readonly Token $token, string $message)
    {
        parent::__construct($message);
    }
}

/** Prints compile and runtime errors in the format the tests expect, and remembers whether there were any. */
final class Reporter
{
    public bool $hadError = false;

    public function errorAtLine(int $line, string $message): void
    {
        $this->report($line, '', $message);
    }

    public function error(Token $token, string $message): void
    {
        $where = $token->type === TokenType::EOF ? ' at end' : " at '{$token->lexeme}'";
        $this->report($token->line, $where, $message);
    }

    public static function runtimeError(LoxRuntimeError $error): void
    {
        fwrite(STDERR, $error->getMessage() . "\n[line {$error->token->line}]\n");
    }

    private function report(int $line, string $where, string $message): void
    {
        fwrite(STDERR, "[line {$line}] Error{$where}: {$message}\n");
        $this->hadError = true;
    }
}

/** Lines printed by the program, written to stdout by main once it ends (also after an error). */
final class Output
{
    /** @var list<string> */
    public array $lines = [];
}
