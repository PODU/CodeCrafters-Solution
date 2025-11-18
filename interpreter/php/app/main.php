<?php

declare(strict_types=1);

error_reporting(E_ALL);

require_once __DIR__ . '/Lox/Token.php';
require_once __DIR__ . '/Lox/Numbers.php';
require_once __DIR__ . '/Lox/Scanner.php';
require_once __DIR__ . '/Lox/Ast.php';
require_once __DIR__ . '/Lox/Parser.php';
require_once __DIR__ . '/Lox/AstPrinter.php';
require_once __DIR__ . '/Lox/Runtime.php';
require_once __DIR__ . '/Lox/Resolver.php';
require_once __DIR__ . '/Lox/Interpreter.php';

use Lox\AstPrinter;
use Lox\Interpreter;
use Lox\LoxRuntimeError;
use Lox\Numbers;
use Lox\Output;
use Lox\Parser;
use Lox\Reporter;
use Lox\Resolver;
use Lox\Scanner;

// Same exit codes as the book's jlox, which got them from sysexits.h.
const SYNTAX_ERROR = 65;
const RUNTIME_ERROR = 70;

function tokenize(string $source, Output $out): int
{
    $reporter = new Reporter();
    foreach ((new Scanner($source, $reporter))->scanTokens() as $token) {
        $literal = match (true) {
            $token->literal === null => 'null',
            is_float($token->literal) => Numbers::literal($token->literal),
            default => $token->literal,
        };
        $out->lines[] = "{$token->type->value} {$token->lexeme} {$literal}";
    }
    return $reporter->hadError ? SYNTAX_ERROR : 0;
}

function parse(string $source, Output $out): int
{
    $reporter = new Reporter();
    $expression = (new Parser((new Scanner($source, $reporter))->scanTokens(), $reporter))->parseExpression();
    if ($reporter->hadError) {
        return SYNTAX_ERROR;
    }
    $out->lines[] = AstPrinter::print($expression);
    return 0;
}

function evaluate(string $source, Output $out): int
{
    $reporter = new Reporter();
    $expression = (new Parser((new Scanner($source, $reporter))->scanTokens(), $reporter))->parseExpression();
    if ($reporter->hadError) {
        return SYNTAX_ERROR;
    }
    try {
        $value = (new Interpreter($out))->evaluate($expression);
    } catch (LoxRuntimeError $error) {
        Reporter::runtimeError($error);
        return RUNTIME_ERROR;
    }
    $out->lines[] = is_float($value) ? Numbers::compact($value) : Interpreter::stringify($value);
    return 0;
}

function run(string $source, Output $out): int
{
    $reporter = new Reporter();
    $program = (new Parser((new Scanner($source, $reporter))->scanTokens(), $reporter))->parseProgram();
    if ($reporter->hadError) {
        return SYNTAX_ERROR;
    }
    $interpreter = new Interpreter($out);
    (new Resolver($interpreter, $reporter))->resolve($program);
    if ($reporter->hadError) {
        return SYNTAX_ERROR;
    }
    try {
        $interpreter->executeAll($program);
    } catch (LoxRuntimeError $error) {
        Reporter::runtimeError($error);
        return RUNTIME_ERROR;
    }
    return 0;
}

if ($argc < 3) {
    fwrite(STDERR, "Usage: ./your_program.sh tokenize|parse|evaluate|run <filename>\n");
    exit(1);
}

$command = $argv[1];
$filename = $argv[2];

if (!in_array($command, ['tokenize', 'parse', 'evaluate', 'run'], true)) {
    fwrite(STDERR, "Unknown command: {$command}\n");
    exit(1);
}

$source = @file_get_contents($filename);
if ($source === false) {
    fwrite(STDERR, "Error reading file: {$filename}\n");
    exit(1);
}

// Lox programs can recurse deeply; PHP itself has no recursion limit, but keep memory generous.
ini_set('memory_limit', '1G');

$out = new Output();
try {
    $code = $command($source, $out);
} finally {
    // Whatever the program printed before failing still belongs on stdout.
    if ($out->lines !== []) {
        fwrite(STDOUT, implode("\n", $out->lines) . "\n");
    }
}
exit($code);
