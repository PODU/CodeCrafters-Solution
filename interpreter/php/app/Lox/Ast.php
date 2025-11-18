<?php

declare(strict_types=1);

namespace Lox;

// Syntax tree nodes. The resolver keys its depth map by object identity (spl_object_id),
// since two textually identical expressions can live in different scopes.

abstract class Expr
{
}

abstract class Stmt
{
}

final class AssignExpr extends Expr
{
    public function __construct(public readonly Token $name, public readonly Expr $value)
    {
    }
}

final class BinaryExpr extends Expr
{
    public function __construct(public readonly Expr $left, public readonly Token $operator, public readonly Expr $right)
    {
    }
}

final class CallExpr extends Expr
{
    /** @param list<Expr> $arguments */
    public function __construct(public readonly Expr $callee, public readonly Token $paren, public readonly array $arguments)
    {
    }
}

final class GetExpr extends Expr
{
    public function __construct(public readonly Expr $object, public readonly Token $name)
    {
    }
}

final class GroupingExpr extends Expr
{
    public function __construct(public readonly Expr $expression)
    {
    }
}

final class LiteralExpr extends Expr
{
    public function __construct(public readonly float|string|bool|null $value)
    {
    }
}

final class LogicalExpr extends Expr
{
    public function __construct(public readonly Expr $left, public readonly Token $operator, public readonly Expr $right)
    {
    }
}

final class SetExpr extends Expr
{
    public function __construct(public readonly Expr $object, public readonly Token $name, public readonly Expr $value)
    {
    }
}

final class SuperExpr extends Expr
{
    public function __construct(public readonly Token $keyword, public readonly Token $method)
    {
    }
}

final class ThisExpr extends Expr
{
    public function __construct(public readonly Token $keyword)
    {
    }
}

final class UnaryExpr extends Expr
{
    public function __construct(public readonly Token $operator, public readonly Expr $right)
    {
    }
}

final class VariableExpr extends Expr
{
    public function __construct(public readonly Token $name)
    {
    }
}

final class BlockStmt extends Stmt
{
    /** @param list<Stmt> $statements */
    public function __construct(public readonly array $statements)
    {
    }
}

final class FunctionStmt extends Stmt
{
    /**
     * @param list<Token> $params
     * @param list<Stmt> $body
     */
    public function __construct(public readonly Token $name, public readonly array $params, public readonly array $body)
    {
    }
}

final class ClassStmt extends Stmt
{
    /** @param list<FunctionStmt> $methods */
    public function __construct(
        public readonly Token $name,
        public readonly ?VariableExpr $superclass, // null when the class doesn't extend anything
        public readonly array $methods,
    ) {
    }
}

final class ExpressionStmt extends Stmt
{
    public function __construct(public readonly Expr $expression)
    {
    }
}

final class IfStmt extends Stmt
{
    public function __construct(public readonly Expr $condition, public readonly Stmt $thenBranch, public readonly ?Stmt $elseBranch)
    {
    }
}

final class PrintStmt extends Stmt
{
    public function __construct(public readonly Expr $expression)
    {
    }
}

final class ReturnStmt extends Stmt
{
    public function __construct(public readonly Token $keyword, public readonly ?Expr $value)
    {
    }
}

final class VarStmt extends Stmt
{
    public function __construct(public readonly Token $name, public readonly ?Expr $initializer)
    {
    }
}

final class WhileStmt extends Stmt
{
    public function __construct(public readonly Expr $condition, public readonly Stmt $body)
    {
    }
}
