<?php

declare(strict_types=1);

namespace Lox;

enum FunctionKind
{
    case NONE;
    case FUNCTION;
    case METHOD;
    case INITIALIZER;
}

enum ClassKind
{
    case NONE;
    case CLASS_;
    case SUBCLASS;
}

/**
 * Runs once over the program before it executes. For every variable use it works out how many
 * scopes out its declaration lives, so a closure keeps seeing the variable it closed over even if
 * a same-named one appears later. It also catches mistakes like returning from top-level code.
 */
final class Resolver
{
    /** Each scope maps a name to whether its initializer has finished. Globals aren't tracked. @var list<array<string, bool>> */
    private array $scopes = [];
    private FunctionKind $currentFunction = FunctionKind::NONE;
    private ClassKind $currentClass = ClassKind::NONE;

    public function __construct(private readonly Interpreter $interpreter, private readonly Reporter $reporter)
    {
    }

    /** @param list<Stmt> $statements */
    public function resolve(array $statements): void
    {
        foreach ($statements as $statement) {
            $this->resolveStmt($statement);
        }
    }

    private function resolveStmt(Stmt $stmt): void
    {
        if ($stmt instanceof BlockStmt) {
            $this->beginScope();
            $this->resolve($stmt->statements);
            $this->endScope();
        } elseif ($stmt instanceof VarStmt) {
            $this->declare($stmt->name);
            if ($stmt->initializer !== null) {
                $this->resolveExpr($stmt->initializer);
            }
            $this->define($stmt->name);
        } elseif ($stmt instanceof FunctionStmt) {
            // Defined before the body is resolved, so a function can call itself.
            $this->declare($stmt->name);
            $this->define($stmt->name);
            $this->resolveFunction($stmt, FunctionKind::FUNCTION);
        } elseif ($stmt instanceof ClassStmt) {
            $this->resolveClass($stmt);
        } elseif ($stmt instanceof ExpressionStmt || $stmt instanceof PrintStmt) {
            $this->resolveExpr($stmt->expression);
        } elseif ($stmt instanceof IfStmt) {
            $this->resolveExpr($stmt->condition);
            $this->resolveStmt($stmt->thenBranch);
            if ($stmt->elseBranch !== null) {
                $this->resolveStmt($stmt->elseBranch);
            }
        } elseif ($stmt instanceof ReturnStmt) {
            if ($this->currentFunction === FunctionKind::NONE) {
                $this->reporter->error($stmt->keyword, "Can't return from top-level code.");
            }
            if ($stmt->value !== null) {
                if ($this->currentFunction === FunctionKind::INITIALIZER) {
                    $this->reporter->error($stmt->keyword, "Can't return a value from an initializer.");
                }
                $this->resolveExpr($stmt->value);
            }
        } elseif ($stmt instanceof WhileStmt) {
            $this->resolveExpr($stmt->condition);
            $this->resolveStmt($stmt->body);
        }
    }

    private function resolveClass(ClassStmt $stmt): void
    {
        $enclosingClass = $this->currentClass;
        $this->currentClass = ClassKind::CLASS_;
        $this->declare($stmt->name);
        $this->define($stmt->name);

        if ($stmt->superclass !== null) {
            if ($stmt->name->lexeme === $stmt->superclass->name->lexeme) {
                $this->reporter->error($stmt->superclass->name, "A class can't inherit from itself.");
            }
            $this->currentClass = ClassKind::SUBCLASS;
            $this->resolveExpr($stmt->superclass);
            // Methods of a subclass sit inside an extra scope that holds "super".
            $this->beginScope();
            $this->scopes[count($this->scopes) - 1]['super'] = true;
        }

        $this->beginScope();
        $this->scopes[count($this->scopes) - 1]['this'] = true;
        foreach ($stmt->methods as $method) {
            $kind = $method->name->lexeme === 'init' ? FunctionKind::INITIALIZER : FunctionKind::METHOD;
            $this->resolveFunction($method, $kind);
        }
        $this->endScope();

        if ($stmt->superclass !== null) {
            $this->endScope();
        }
        $this->currentClass = $enclosingClass;
    }

    private function resolveFunction(FunctionStmt $function, FunctionKind $kind): void
    {
        $enclosingFunction = $this->currentFunction;
        $this->currentFunction = $kind;
        $this->beginScope();
        foreach ($function->params as $param) {
            $this->declare($param);
            $this->define($param);
        }
        $this->resolve($function->body);
        $this->endScope();
        $this->currentFunction = $enclosingFunction;
    }

    private function resolveExpr(Expr $expr): void
    {
        if ($expr instanceof VariableExpr) {
            $top = count($this->scopes) - 1;
            if ($top >= 0 && ($this->scopes[$top][$expr->name->lexeme] ?? null) === false) {
                $this->reporter->error($expr->name, "Can't read local variable in its own initializer.");
            }
            $this->resolveLocal($expr, $expr->name);
        } elseif ($expr instanceof AssignExpr) {
            $this->resolveExpr($expr->value);
            $this->resolveLocal($expr, $expr->name);
        } elseif ($expr instanceof BinaryExpr || $expr instanceof LogicalExpr) {
            $this->resolveExpr($expr->left);
            $this->resolveExpr($expr->right);
        } elseif ($expr instanceof CallExpr) {
            $this->resolveExpr($expr->callee);
            foreach ($expr->arguments as $argument) {
                $this->resolveExpr($argument);
            }
        } elseif ($expr instanceof GetExpr) {
            $this->resolveExpr($expr->object);
        } elseif ($expr instanceof SetExpr) {
            $this->resolveExpr($expr->value);
            $this->resolveExpr($expr->object);
        } elseif ($expr instanceof GroupingExpr) {
            $this->resolveExpr($expr->expression);
        } elseif ($expr instanceof UnaryExpr) {
            $this->resolveExpr($expr->right);
        } elseif ($expr instanceof ThisExpr) {
            if ($this->currentClass === ClassKind::NONE) {
                $this->reporter->error($expr->keyword, "Can't use 'this' outside of a class.");
            } else {
                $this->resolveLocal($expr, $expr->keyword);
            }
        } elseif ($expr instanceof SuperExpr) {
            if ($this->currentClass === ClassKind::NONE) {
                $this->reporter->error($expr->keyword, "Can't use 'super' outside of a class.");
            } elseif ($this->currentClass !== ClassKind::SUBCLASS) {
                $this->reporter->error($expr->keyword, "Can't use 'super' in a class with no superclass.");
            } else {
                $this->resolveLocal($expr, $expr->keyword);
            }
        }
        // Literals have nothing to resolve.
    }

    /** Tells the interpreter how many scopes out the name lives. Nothing found means it's a global. */
    private function resolveLocal(Expr $expr, Token $name): void
    {
        for ($i = count($this->scopes) - 1; $i >= 0; $i--) {
            if (array_key_exists($name->lexeme, $this->scopes[$i])) {
                $this->interpreter->resolve($expr, count($this->scopes) - 1 - $i);
                return;
            }
        }
    }

    private function beginScope(): void
    {
        $this->scopes[] = [];
    }

    private function endScope(): void
    {
        array_pop($this->scopes);
    }

    /** Declared but not ready yet, so its own initializer can't read it. */
    private function declare(Token $name): void
    {
        $top = count($this->scopes) - 1;
        if ($top < 0) {
            return;
        }
        if (array_key_exists($name->lexeme, $this->scopes[$top])) {
            $this->reporter->error($name, 'Already a variable with this name in this scope.');
        }
        $this->scopes[$top][$name->lexeme] = false;
    }

    private function define(Token $name): void
    {
        $top = count($this->scopes) - 1;
        if ($top >= 0) {
            $this->scopes[$top][$name->lexeme] = true;
        }
    }
}
