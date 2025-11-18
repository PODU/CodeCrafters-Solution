<?php

declare(strict_types=1);

namespace Lox;

// Runtime values that aren't plain PHP ones. Lox nil, booleans, numbers and strings are
// PHP null, bool, float and string.

/** One scope's variables, plus a link to the scope around it. */
final class Environment
{
    /** @var array<string, mixed> */
    public array $values = [];

    public function __construct(public readonly ?Environment $enclosing = null)
    {
    }

    /** Redefining is fine: at the top level, var a = 1; var a = 2; is allowed. */
    public function define(string $name, mixed $value): void
    {
        $this->values[$name] = $value;
    }

    /** Only used for globals. Locals are found by distance, through getAt. */
    public function get(Token $name): mixed
    {
        for ($env = $this; $env !== null; $env = $env->enclosing) {
            if (array_key_exists($name->lexeme, $env->values)) {
                return $env->values[$name->lexeme];
            }
        }
        throw new LoxRuntimeError($name, "Undefined variable '{$name->lexeme}'.");
    }

    public function assign(Token $name, mixed $value): void
    {
        for ($env = $this; $env !== null; $env = $env->enclosing) {
            if (array_key_exists($name->lexeme, $env->values)) {
                $env->values[$name->lexeme] = $value;
                return;
            }
        }
        throw new LoxRuntimeError($name, "Undefined variable '{$name->lexeme}'.");
    }

    public function getAt(int $distance, string $name): mixed
    {
        return $this->ancestor($distance)->values[$name] ?? null;
    }

    public function assignAt(int $distance, Token $name, mixed $value): void
    {
        $this->ancestor($distance)->values[$name->lexeme] = $value;
    }

    public function ancestor(int $distance): Environment
    {
        $env = $this;
        for ($i = 0; $i < $distance; $i++) {
            $env = $env->enclosing;
        }
        return $env;
    }
}

/** Unwinds out of a function body when a return statement runs. */
final class ReturnValue extends \Exception
{
    public function __construct(public readonly mixed $value)
    {
        parent::__construct('return');
    }
}

/** Anything that can go before (...): functions, classes, and native functions like clock. */
interface LoxCallable
{
    public function arity(): int;

    /** @param list<mixed> $arguments */
    public function call(Interpreter $interpreter, array $arguments): mixed;
}

final class NativeClock implements LoxCallable
{
    public function arity(): int
    {
        return 0;
    }

    public function call(Interpreter $interpreter, array $arguments): mixed
    {
        return microtime(true);
    }

    public function __toString(): string
    {
        return '<native fn>';
    }
}

final class LoxFunction implements LoxCallable
{
    public function __construct(
        private readonly FunctionStmt $declaration,
        private readonly Environment $closure,
        private readonly bool $isInitializer,
    ) {
    }

    /** A copy of this method with "this" pointing at the given instance. */
    public function bind(LoxInstance $instance): LoxFunction
    {
        $env = new Environment($this->closure);
        $env->define('this', $instance);
        return new LoxFunction($this->declaration, $env, $this->isInitializer);
    }

    public function arity(): int
    {
        return count($this->declaration->params);
    }

    public function call(Interpreter $interpreter, array $arguments): mixed
    {
        $env = new Environment($this->closure);
        foreach ($this->declaration->params as $i => $param) {
            $env->define($param->lexeme, $arguments[$i]);
        }
        try {
            $interpreter->executeBlock($this->declaration->body, $env);
        } catch (ReturnValue $returned) {
            // A bare "return;" inside init still hands back the instance.
            return $this->isInitializer ? $this->closure->getAt(0, 'this') : $returned->value;
        }
        return $this->isInitializer ? $this->closure->getAt(0, 'this') : null;
    }

    public function __toString(): string
    {
        return "<fn {$this->declaration->name->lexeme}>";
    }
}

final class LoxClass implements LoxCallable
{
    /** @param array<string, LoxFunction> $methods */
    public function __construct(
        public readonly string $name,
        private readonly ?LoxClass $superclass,
        private readonly array $methods,
    ) {
    }

    /** Looks in this class first, then up the chain of superclasses. */
    public function findMethod(string $name): ?LoxFunction
    {
        return $this->methods[$name] ?? $this->superclass?->findMethod($name);
    }

    /** Calling a class makes an instance and runs init, if there is one, with the arguments. */
    public function call(Interpreter $interpreter, array $arguments): mixed
    {
        $instance = new LoxInstance($this);
        $this->findMethod('init')?->bind($instance)->call($interpreter, $arguments);
        return $instance;
    }

    public function arity(): int
    {
        return $this->findMethod('init')?->arity() ?? 0;
    }

    public function __toString(): string
    {
        return $this->name;
    }
}

final class LoxInstance
{
    /** @var array<string, mixed> */
    private array $fields = [];

    public function __construct(private readonly LoxClass $class)
    {
    }

    /** Fields win over methods, so a field can shadow a method of the same name. */
    public function get(Token $name): mixed
    {
        if (array_key_exists($name->lexeme, $this->fields)) {
            return $this->fields[$name->lexeme];
        }
        $method = $this->class->findMethod($name->lexeme);
        if ($method !== null) {
            return $method->bind($this);
        }
        throw new LoxRuntimeError($name, "Undefined property '{$name->lexeme}'.");
    }

    public function set(Token $name, mixed $value): void
    {
        $this->fields[$name->lexeme] = $value;
    }

    public function __toString(): string
    {
        return "{$this->class->name} instance";
    }
}
