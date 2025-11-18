<?php

declare(strict_types=1);

namespace Lox;

final class Interpreter
{
    public readonly Environment $globals;
    private Environment $environment;

    /** Keyed by spl_object_id: two identical "a" expressions can live in different scopes. @var array<int, int> */
    private array $localDepths = [];

    public function __construct(private readonly Output $out)
    {
        $this->globals = new Environment();
        $this->environment = $this->globals;
        $this->globals->define('clock', new NativeClock());
    }

    /** Called by the resolver for every variable that isn't a global. */
    public function resolve(Expr $expr, int $depth): void
    {
        $this->localDepths[spl_object_id($expr)] = $depth;
    }

    /** @param list<Stmt> $statements */
    public function executeAll(array $statements): void
    {
        foreach ($statements as $statement) {
            $this->execute($statement);
        }
    }

    /** Only false and nil are falsey. Everything else, including 0 and "", is true. */
    public static function isTruthy(mixed $value): bool
    {
        return $value !== null && $value !== false;
    }

    /**
     * === already gives Lox's rules: different types are never equal, numbers compare as IEEE
     * doubles (so -0 == 0 and NaN != NaN), strings by content and objects by identity.
     */
    public static function isEqual(mixed $a, mixed $b): bool
    {
        return $a === $b;
    }

    public static function stringify(mixed $value): string
    {
        return match (true) {
            $value === null => 'nil',
            $value === true => 'true',
            $value === false => 'false',
            is_float($value) => Numbers::plain($value),
            default => (string) $value,
        };
    }

    private function execute(Stmt $stmt): void
    {
        if ($stmt instanceof ExpressionStmt) {
            $this->evaluate($stmt->expression);
        } elseif ($stmt instanceof PrintStmt) {
            $this->out->lines[] = self::stringify($this->evaluate($stmt->expression));
        } elseif ($stmt instanceof VarStmt) {
            $value = $stmt->initializer === null ? null : $this->evaluate($stmt->initializer);
            $this->environment->define($stmt->name->lexeme, $value);
        } elseif ($stmt instanceof BlockStmt) {
            $this->executeBlock($stmt->statements, new Environment($this->environment));
        } elseif ($stmt instanceof IfStmt) {
            if (self::isTruthy($this->evaluate($stmt->condition))) {
                $this->execute($stmt->thenBranch);
            } elseif ($stmt->elseBranch !== null) {
                $this->execute($stmt->elseBranch);
            }
        } elseif ($stmt instanceof WhileStmt) {
            while (self::isTruthy($this->evaluate($stmt->condition))) {
                $this->execute($stmt->body);
            }
        } elseif ($stmt instanceof FunctionStmt) {
            $this->environment->define($stmt->name->lexeme, new LoxFunction($stmt, $this->environment, false));
        } elseif ($stmt instanceof ReturnStmt) {
            throw new ReturnValue($stmt->value === null ? null : $this->evaluate($stmt->value));
        } elseif ($stmt instanceof ClassStmt) {
            $this->defineClass($stmt);
        }
    }

    /** @param list<Stmt> $statements */
    public function executeBlock(array $statements, Environment $scope): void
    {
        $previous = $this->environment;
        try {
            $this->environment = $scope;
            foreach ($statements as $statement) {
                $this->execute($statement);
            }
        } finally {
            $this->environment = $previous; // also on errors and returns, which unwind through here
        }
    }

    private function defineClass(ClassStmt $stmt): void
    {
        $superclass = null;
        if ($stmt->superclass !== null) {
            $superclass = $this->evaluate($stmt->superclass);
            if (!$superclass instanceof LoxClass) {
                throw new LoxRuntimeError($stmt->superclass->name, 'Superclass must be a class.');
            }
        }

        $this->environment->define($stmt->name->lexeme, null);
        if ($superclass !== null) {
            // Matches the extra scope the resolver made, so "super" sits where it expects.
            $this->environment = new Environment($this->environment);
            $this->environment->define('super', $superclass);
        }

        $methods = [];
        foreach ($stmt->methods as $method) {
            $methods[$method->name->lexeme] = new LoxFunction($method, $this->environment, $method->name->lexeme === 'init');
        }
        $class = new LoxClass($stmt->name->lexeme, $superclass, $methods);

        if ($superclass !== null) {
            $this->environment = $this->environment->enclosing;
        }
        $this->environment->assign($stmt->name, $class);
    }

    public function evaluate(Expr $expr): mixed
    {
        if ($expr instanceof LiteralExpr) {
            return $expr->value;
        }
        if ($expr instanceof GroupingExpr) {
            return $this->evaluate($expr->expression);
        }
        if ($expr instanceof UnaryExpr) {
            $right = $this->evaluate($expr->right);
            if ($expr->operator->type === TokenType::BANG) {
                return !self::isTruthy($right);
            }
            return -self::number($expr->operator, $right, 'Operand must be a number.');
        }
        if ($expr instanceof BinaryExpr) {
            return $this->binary($expr);
        }
        if ($expr instanceof LogicalExpr) {
            // Short-circuits, and hands back the operand itself rather than true or false.
            $left = $this->evaluate($expr->left);
            if (($expr->operator->type === TokenType::OR) === self::isTruthy($left)) {
                return $left;
            }
            return $this->evaluate($expr->right);
        }
        if ($expr instanceof VariableExpr) {
            return $this->lookUp($expr->name, $expr);
        }
        if ($expr instanceof AssignExpr) {
            $value = $this->evaluate($expr->value);
            $depth = $this->localDepths[spl_object_id($expr)] ?? null;
            if ($depth !== null) {
                $this->environment->assignAt($depth, $expr->name, $value);
            } else {
                $this->globals->assign($expr->name, $value);
            }
            return $value;
        }
        if ($expr instanceof CallExpr) {
            return $this->call($expr);
        }
        if ($expr instanceof GetExpr) {
            $object = $this->evaluate($expr->object);
            if ($object instanceof LoxInstance) {
                return $object->get($expr->name);
            }
            throw new LoxRuntimeError($expr->name, 'Only instances have properties.');
        }
        if ($expr instanceof SetExpr) {
            $object = $this->evaluate($expr->object);
            if (!$object instanceof LoxInstance) {
                throw new LoxRuntimeError($expr->name, 'Only instances have fields.');
            }
            $value = $this->evaluate($expr->value);
            $object->set($expr->name, $value);
            return $value;
        }
        if ($expr instanceof ThisExpr) {
            return $this->lookUp($expr->keyword, $expr);
        }
        if ($expr instanceof SuperExpr) {
            return $this->superMethod($expr);
        }
        throw new \LogicException('unexpected node ' . $expr::class);
    }

    private function binary(BinaryExpr $expr): mixed
    {
        $left = $this->evaluate($expr->left);
        $right = $this->evaluate($expr->right);
        $operator = $expr->operator;

        switch ($operator->type) {
            case TokenType::PLUS:
                if (is_float($left) && is_float($right)) {
                    return $left + $right;
                }
                if (is_string($left) && is_string($right)) {
                    return $left . $right;
                }
                throw new LoxRuntimeError($operator, 'Operands must be two numbers or two strings.');
            case TokenType::EQUAL_EQUAL:
                return self::isEqual($left, $right);
            case TokenType::BANG_EQUAL:
                return !self::isEqual($left, $right);
            default:
                break; // everything else needs two numbers, checked below
        }

        $a = self::number($operator, $left, 'Operands must be numbers.');
        $b = self::number($operator, $right, 'Operands must be numbers.');
        return match ($operator->type) {
            TokenType::MINUS => $a - $b,
            TokenType::STAR => $a * $b,
            TokenType::SLASH => fdiv($a, $b), // dividing by zero gives INF or NAN instead of throwing
            TokenType::GREATER => $a > $b,
            TokenType::GREATER_EQUAL => $a >= $b,
            TokenType::LESS => $a < $b,
            TokenType::LESS_EQUAL => $a <= $b,
        };
    }

    private function call(CallExpr $expr): mixed
    {
        $callee = $this->evaluate($expr->callee);
        $arguments = [];
        foreach ($expr->arguments as $argument) {
            $arguments[] = $this->evaluate($argument);
        }
        if (!$callee instanceof LoxCallable) {
            throw new LoxRuntimeError($expr->paren, 'Can only call functions and classes.');
        }
        if (count($arguments) !== $callee->arity()) {
            throw new LoxRuntimeError(
                $expr->paren,
                'Expected ' . $callee->arity() . ' arguments but got ' . count($arguments) . '.',
            );
        }
        return $callee->call($this, $arguments);
    }

    private function superMethod(SuperExpr $expr): mixed
    {
        $depth = $this->localDepths[spl_object_id($expr)];
        $superclass = $this->environment->getAt($depth, 'super');
        // "this" always lives one scope inside the scope that holds "super".
        $instance = $this->environment->getAt($depth - 1, 'this');
        $method = $superclass->findMethod($expr->method->lexeme);
        if ($method === null) {
            throw new LoxRuntimeError($expr->method, "Undefined property '{$expr->method->lexeme}'.");
        }
        return $method->bind($instance);
    }

    private function lookUp(Token $name, Expr $expr): mixed
    {
        $depth = $this->localDepths[spl_object_id($expr)] ?? null;
        return $depth !== null ? $this->environment->getAt($depth, $name->lexeme) : $this->globals->get($name);
    }

    private static function number(Token $operator, mixed $operand, string $message): float
    {
        if (is_float($operand)) {
            return $operand;
        }
        throw new LoxRuntimeError($operator, $message);
    }
}
