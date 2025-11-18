<?php

declare(strict_types=1);

namespace Lox;

final class ParseError extends \Exception
{
}

/**
 * A recursive descent parser: one method per grammar rule, from lowest precedence (assignment)
 * down to primary. After an error it skips ahead to the next statement, so one mistake doesn't
 * hide the others.
 */
final class Parser
{
    private const MAX_ARGUMENTS = 255;

    private int $current = 0;

    /** @param list<Token> $tokens */
    public function __construct(private readonly array $tokens, private readonly Reporter $reporter)
    {
    }

    /** For the parse and evaluate commands, where the input is one expression. Null after an error. */
    public function parseExpression(): ?Expr
    {
        try {
            return $this->expression();
        } catch (ParseError) {
            return null;
        }
    }

    /** @return list<Stmt> */
    public function parseProgram(): array
    {
        $statements = [];
        while (!$this->isAtEnd()) {
            $statement = $this->declaration();
            if ($statement !== null) {
                $statements[] = $statement;
            }
        }
        return $statements;
    }

    private function declaration(): ?Stmt
    {
        try {
            if ($this->match(TokenType::CLASS_)) {
                return $this->classDeclaration();
            }
            if ($this->match(TokenType::FUN)) {
                return $this->functionDeclaration('function');
            }
            if ($this->match(TokenType::VAR)) {
                return $this->varDeclaration();
            }
            return $this->statement();
        } catch (ParseError) {
            $this->synchronize();
            return null;
        }
    }

    private function classDeclaration(): Stmt
    {
        $name = $this->consume(TokenType::IDENTIFIER, 'Expect class name.');
        $superclass = null;
        if ($this->match(TokenType::LESS)) {
            $this->consume(TokenType::IDENTIFIER, 'Expect superclass name.');
            $superclass = new VariableExpr($this->previous());
        }
        $this->consume(TokenType::LEFT_BRACE, "Expect '{' before class body.");
        $methods = [];
        while (!$this->check(TokenType::RIGHT_BRACE) && !$this->isAtEnd()) {
            $methods[] = $this->functionDeclaration('method');
        }
        $this->consume(TokenType::RIGHT_BRACE, "Expect '}' after class body.");
        return new ClassStmt($name, $superclass, $methods);
    }

    private function functionDeclaration(string $kind): FunctionStmt
    {
        $name = $this->consume(TokenType::IDENTIFIER, "Expect {$kind} name.");
        $this->consume(TokenType::LEFT_PAREN, "Expect '(' after {$kind} name.");
        $parameters = [];
        if (!$this->check(TokenType::RIGHT_PAREN)) {
            do {
                if (count($parameters) >= self::MAX_ARGUMENTS) {
                    $this->error($this->peek(), "Can't have more than 255 parameters.");
                }
                $parameters[] = $this->consume(TokenType::IDENTIFIER, 'Expect parameter name.');
            } while ($this->match(TokenType::COMMA));
        }
        $this->consume(TokenType::RIGHT_PAREN, "Expect ')' after parameters.");
        $this->consume(TokenType::LEFT_BRACE, "Expect '{' before {$kind} body.");
        return new FunctionStmt($name, $parameters, $this->block());
    }

    private function varDeclaration(): Stmt
    {
        $name = $this->consume(TokenType::IDENTIFIER, 'Expect variable name.');
        $initializer = $this->match(TokenType::EQUAL) ? $this->expression() : null;
        $this->consume(TokenType::SEMICOLON, "Expect ';' after variable declaration.");
        return new VarStmt($name, $initializer);
    }

    private function statement(): Stmt
    {
        if ($this->match(TokenType::FOR)) {
            return $this->forStatement();
        }
        if ($this->match(TokenType::IF)) {
            return $this->ifStatement();
        }
        if ($this->match(TokenType::PRINT)) {
            $value = $this->expression();
            $this->consume(TokenType::SEMICOLON, "Expect ';' after value.");
            return new PrintStmt($value);
        }
        if ($this->match(TokenType::RETURN)) {
            return $this->returnStatement();
        }
        if ($this->match(TokenType::WHILE)) {
            $this->consume(TokenType::LEFT_PAREN, "Expect '(' after 'while'.");
            $condition = $this->expression();
            $this->consume(TokenType::RIGHT_PAREN, "Expect ')' after condition.");
            return new WhileStmt($condition, $this->statement());
        }
        if ($this->match(TokenType::LEFT_BRACE)) {
            return new BlockStmt($this->block());
        }
        $expression = $this->expression();
        $this->consume(TokenType::SEMICOLON, "Expect ';' after expression.");
        return new ExpressionStmt($expression);
    }

    /** There's no for loop at runtime. It becomes a while loop wrapped in a block. */
    private function forStatement(): Stmt
    {
        $this->consume(TokenType::LEFT_PAREN, "Expect '(' after 'for'.");
        if ($this->match(TokenType::SEMICOLON)) {
            $initializer = null;
        } elseif ($this->match(TokenType::VAR)) {
            $initializer = $this->varDeclaration();
        } else {
            $expression = $this->expression();
            $this->consume(TokenType::SEMICOLON, "Expect ';' after expression.");
            $initializer = new ExpressionStmt($expression);
        }

        $condition = $this->check(TokenType::SEMICOLON) ? new LiteralExpr(true) : $this->expression();
        $this->consume(TokenType::SEMICOLON, "Expect ';' after loop condition.");
        $increment = $this->check(TokenType::RIGHT_PAREN) ? null : $this->expression();
        $this->consume(TokenType::RIGHT_PAREN, "Expect ')' after for clauses.");

        $body = $this->statement();
        if ($increment !== null) {
            $body = new BlockStmt([$body, new ExpressionStmt($increment)]);
        }
        $loop = new WhileStmt($condition, $body);
        return $initializer === null ? $loop : new BlockStmt([$initializer, $loop]);
    }

    private function ifStatement(): Stmt
    {
        $this->consume(TokenType::LEFT_PAREN, "Expect '(' after 'if'.");
        $condition = $this->expression();
        $this->consume(TokenType::RIGHT_PAREN, "Expect ')' after if condition.");
        $thenBranch = $this->statement();
        // An else belongs to the nearest if, which is what grabbing it right here does.
        $elseBranch = $this->match(TokenType::ELSE) ? $this->statement() : null;
        return new IfStmt($condition, $thenBranch, $elseBranch);
    }

    private function returnStatement(): Stmt
    {
        $keyword = $this->previous();
        $value = $this->check(TokenType::SEMICOLON) ? null : $this->expression();
        $this->consume(TokenType::SEMICOLON, "Expect ';' after return value.");
        return new ReturnStmt($keyword, $value);
    }

    /** @return list<Stmt> */
    private function block(): array
    {
        $statements = [];
        while (!$this->check(TokenType::RIGHT_BRACE) && !$this->isAtEnd()) {
            $statement = $this->declaration();
            if ($statement !== null) {
                $statements[] = $statement;
            }
        }
        $this->consume(TokenType::RIGHT_BRACE, "Expect '}' after block.");
        return $statements;
    }

    // Expressions, from loosest to tightest.
    private function expression(): Expr
    {
        return $this->assignment();
    }

    private function assignment(): Expr
    {
        $target = $this->logicOr();
        if ($this->match(TokenType::EQUAL)) {
            $equals = $this->previous();
            $value = $this->assignment(); // right associative: a = b = c
            // Only after parsing the left side do we learn it was an assignment, so check it's assignable.
            if ($target instanceof VariableExpr) {
                return new AssignExpr($target->name, $value);
            }
            if ($target instanceof GetExpr) {
                return new SetExpr($target->object, $target->name, $value);
            }
            $this->error($equals, 'Invalid assignment target.');
        }
        return $target;
    }

    private function logicOr(): Expr
    {
        $expr = $this->logicAnd();
        while ($this->match(TokenType::OR)) {
            $operator = $this->previous();
            $expr = new LogicalExpr($expr, $operator, $this->logicAnd());
        }
        return $expr;
    }

    private function logicAnd(): Expr
    {
        $expr = $this->equality();
        while ($this->match(TokenType::AND)) {
            $operator = $this->previous();
            $expr = new LogicalExpr($expr, $operator, $this->equality());
        }
        return $expr;
    }

    private function binary(callable $operand, TokenType ...$types): Expr
    {
        $expr = $operand();
        while ($this->match(...$types)) {
            $operator = $this->previous();
            $expr = new BinaryExpr($expr, $operator, $operand());
        }
        return $expr;
    }

    private function equality(): Expr
    {
        return $this->binary($this->comparison(...), TokenType::BANG_EQUAL, TokenType::EQUAL_EQUAL);
    }

    private function comparison(): Expr
    {
        return $this->binary($this->term(...), TokenType::GREATER, TokenType::GREATER_EQUAL, TokenType::LESS, TokenType::LESS_EQUAL);
    }

    private function term(): Expr
    {
        return $this->binary($this->factor(...), TokenType::MINUS, TokenType::PLUS);
    }

    private function factor(): Expr
    {
        return $this->binary($this->unary(...), TokenType::SLASH, TokenType::STAR);
    }

    private function unary(): Expr
    {
        if ($this->match(TokenType::BANG, TokenType::MINUS)) {
            $operator = $this->previous();
            return new UnaryExpr($operator, $this->unary());
        }
        return $this->call();
    }

    private function call(): Expr
    {
        $expr = $this->primary();
        while (true) {
            if ($this->match(TokenType::LEFT_PAREN)) {
                $expr = $this->finishCall($expr);
            } elseif ($this->match(TokenType::DOT)) {
                $expr = new GetExpr($expr, $this->consume(TokenType::IDENTIFIER, "Expect property name after '.'."));
            } else {
                return $expr;
            }
        }
    }

    private function finishCall(Expr $callee): Expr
    {
        $arguments = [];
        if (!$this->check(TokenType::RIGHT_PAREN)) {
            do {
                if (count($arguments) >= self::MAX_ARGUMENTS) {
                    $this->error($this->peek(), "Can't have more than 255 arguments.");
                }
                $arguments[] = $this->expression();
            } while ($this->match(TokenType::COMMA));
        }
        $paren = $this->consume(TokenType::RIGHT_PAREN, "Expect ')' after arguments.");
        return new CallExpr($callee, $paren, $arguments);
    }

    private function primary(): Expr
    {
        if ($this->match(TokenType::FALSE_)) {
            return new LiteralExpr(false);
        }
        if ($this->match(TokenType::TRUE_)) {
            return new LiteralExpr(true);
        }
        if ($this->match(TokenType::NIL)) {
            return new LiteralExpr(null);
        }
        if ($this->match(TokenType::NUMBER, TokenType::STRING)) {
            return new LiteralExpr($this->previous()->literal);
        }
        if ($this->match(TokenType::SUPER)) {
            $keyword = $this->previous();
            $this->consume(TokenType::DOT, "Expect '.' after 'super'.");
            return new SuperExpr($keyword, $this->consume(TokenType::IDENTIFIER, 'Expect superclass method name.'));
        }
        if ($this->match(TokenType::THIS)) {
            return new ThisExpr($this->previous());
        }
        if ($this->match(TokenType::IDENTIFIER)) {
            return new VariableExpr($this->previous());
        }
        if ($this->match(TokenType::LEFT_PAREN)) {
            $expr = $this->expression();
            $this->consume(TokenType::RIGHT_PAREN, "Expect ')' after expression.");
            return new GroupingExpr($expr);
        }
        throw $this->error($this->peek(), 'Expect expression.');
    }

    private function match(TokenType ...$types): bool
    {
        foreach ($types as $type) {
            if ($this->check($type)) {
                $this->advance();
                return true;
            }
        }
        return false;
    }

    private function consume(TokenType $type, string $message): Token
    {
        if ($this->check($type)) {
            return $this->advance();
        }
        throw $this->error($this->peek(), $message);
    }

    private function check(TokenType $type): bool
    {
        return !$this->isAtEnd() && $this->peek()->type === $type;
    }

    private function advance(): Token
    {
        if (!$this->isAtEnd()) {
            $this->current++;
        }
        return $this->previous();
    }

    private function isAtEnd(): bool
    {
        return $this->peek()->type === TokenType::EOF;
    }

    private function peek(): Token
    {
        return $this->tokens[$this->current];
    }

    private function previous(): Token
    {
        return $this->tokens[$this->current - 1];
    }

    /** Reports the error and hands back an exception, for the caller to throw if it needs to unwind. */
    private function error(Token $token, string $message): ParseError
    {
        $this->reporter->error($token, $message);
        return new ParseError($message);
    }

    /** Skips tokens until we're probably at the start of a fresh statement. */
    private function synchronize(): void
    {
        $this->advance();
        while (!$this->isAtEnd()) {
            if ($this->previous()->type === TokenType::SEMICOLON) {
                return;
            }
            switch ($this->peek()->type) {
                case TokenType::CLASS_:
                case TokenType::FUN:
                case TokenType::VAR:
                case TokenType::FOR:
                case TokenType::IF:
                case TokenType::WHILE:
                case TokenType::PRINT:
                case TokenType::RETURN:
                    return;
                default:
                    $this->advance();
            }
        }
    }
}
