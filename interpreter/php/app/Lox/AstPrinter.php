<?php

declare(strict_types=1);

namespace Lox;

/** Prints an expression in Lisp style, like (* (- 1.0) (group 2.0)), for the parse command. */
final class AstPrinter
{
    public static function print(Expr $expr): string
    {
        return match (true) {
            $expr instanceof BinaryExpr, $expr instanceof LogicalExpr =>
                self::wrap($expr->operator->lexeme, $expr->left, $expr->right),
            $expr instanceof GroupingExpr => self::wrap('group', $expr->expression),
            $expr instanceof UnaryExpr => self::wrap($expr->operator->lexeme, $expr->right),
            $expr instanceof LiteralExpr => self::literal($expr->value),
            $expr instanceof VariableExpr => $expr->name->lexeme,
            $expr instanceof AssignExpr => self::wrap('= ' . $expr->name->lexeme, $expr->value),
            $expr instanceof CallExpr => '(call ' . self::print($expr->callee)
                . implode('', array_map(fn (Expr $a) => ' ' . self::print($a), $expr->arguments)) . ')',
            $expr instanceof GetExpr => '(. ' . self::print($expr->object) . ' ' . $expr->name->lexeme . ')',
            $expr instanceof SetExpr => '(= ' . self::print($expr->object) . ' ' . $expr->name->lexeme . ' '
                . self::print($expr->value) . ')',
            $expr instanceof ThisExpr => 'this',
            $expr instanceof SuperExpr => '(super ' . $expr->method->lexeme . ')',
        };
    }

    private static function literal(float|string|bool|null $value): string
    {
        return match (true) {
            $value === null => 'nil',
            $value === true => 'true',
            $value === false => 'false',
            is_float($value) => Numbers::literal($value),
            default => $value,
        };
    }

    private static function wrap(string $name, Expr ...$parts): string
    {
        return '(' . $name . implode('', array_map(fn (Expr $p) => ' ' . self::print($p), $parts)) . ')';
    }
}
