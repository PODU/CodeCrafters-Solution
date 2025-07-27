"""Runtime values that aren't plain Python ones: environments, functions, classes and instances.

Lox values map to Python as nil -> None, booleans -> bool, numbers -> float, strings -> str.
"""
import time
from typing import Optional

from . import ast
from .reporter import LoxRuntimeError
from .tokens import Token


class Environment:
    """One scope's variables, plus a link to the scope around it."""

    def __init__(self, enclosing: Optional["Environment"] = None):
        self.enclosing = enclosing
        self.values: dict[str, object] = {}

    def define(self, name: str, value: object):
        # Redefining is fine: at the top level, var a = 1; var a = 2; is allowed.
        self.values[name] = value

    def get(self, name: Token) -> object:
        """Only used for globals. Locals are found by distance, through get_at."""
        env = self
        while env is not None:
            if name.lexeme in env.values:
                return env.values[name.lexeme]
            env = env.enclosing
        raise LoxRuntimeError(name, "Undefined variable '%s'." % name.lexeme)

    def assign(self, name: Token, value: object):
        env = self
        while env is not None:
            if name.lexeme in env.values:
                env.values[name.lexeme] = value
                return
            env = env.enclosing
        raise LoxRuntimeError(name, "Undefined variable '%s'." % name.lexeme)

    def ancestor(self, distance: int) -> "Environment":
        env = self
        for _ in range(distance):
            env = env.enclosing
        return env

    def get_at(self, distance: int, name: str) -> object:
        return self.ancestor(distance).values.get(name)

    def assign_at(self, distance: int, name: Token, value: object):
        self.ancestor(distance).values[name.lexeme] = value


class ReturnValue(Exception):
    """Unwinds out of a function body when a return statement runs."""

    def __init__(self, value: object):
        super().__init__()
        self.value = value


class LoxCallable:
    """Anything that can go before (...): functions, classes, and native functions like clock."""

    def arity(self) -> int:
        raise NotImplementedError

    def call(self, interpreter, arguments: list) -> object:
        raise NotImplementedError


class Clock(LoxCallable):
    def arity(self) -> int:
        return 0

    def call(self, interpreter, arguments: list) -> object:
        return time.time()

    def __str__(self) -> str:
        return "<native fn>"


class LoxFunction(LoxCallable):
    def __init__(self, declaration: ast.Function, closure: Environment, is_initializer: bool):
        self.declaration = declaration
        self.closure = closure
        self.is_initializer = is_initializer

    def bind(self, instance: "LoxInstance") -> "LoxFunction":
        """A copy of this method with "this" pointing at the given instance."""
        env = Environment(self.closure)
        env.define("this", instance)
        return LoxFunction(self.declaration, env, self.is_initializer)

    def arity(self) -> int:
        return len(self.declaration.params)

    def call(self, interpreter, arguments: list) -> object:
        env = Environment(self.closure)
        for param, argument in zip(self.declaration.params, arguments):
            env.define(param.lexeme, argument)
        try:
            interpreter.execute_block(self.declaration.body, env)
        except ReturnValue as returned:
            # A bare "return;" inside init still hands back the instance.
            return self.closure.get_at(0, "this") if self.is_initializer else returned.value
        return self.closure.get_at(0, "this") if self.is_initializer else None

    def __str__(self) -> str:
        return "<fn %s>" % self.declaration.name.lexeme


class LoxClass(LoxCallable):
    def __init__(self, name: str, superclass: Optional["LoxClass"], methods: dict[str, LoxFunction]):
        self.name = name
        self.superclass = superclass
        self.methods = methods

    def find_method(self, name: str) -> Optional[LoxFunction]:
        """Looks in this class first, then up the chain of superclasses."""
        klass = self
        while klass is not None:
            if name in klass.methods:
                return klass.methods[name]
            klass = klass.superclass
        return None

    def call(self, interpreter, arguments: list) -> object:
        """Calling a class makes an instance and runs init, if there is one, with the arguments."""
        instance = LoxInstance(self)
        initializer = self.find_method("init")
        if initializer is not None:
            initializer.bind(instance).call(interpreter, arguments)
        return instance

    def arity(self) -> int:
        initializer = self.find_method("init")
        return 0 if initializer is None else initializer.arity()

    def __str__(self) -> str:
        return self.name


class LoxInstance:
    def __init__(self, klass: LoxClass):
        self.klass = klass
        self.fields: dict[str, object] = {}

    def get(self, name: Token) -> object:
        """Fields win over methods, so a field can shadow a method of the same name."""
        if name.lexeme in self.fields:
            return self.fields[name.lexeme]
        method = self.klass.find_method(name.lexeme)
        if method is not None:
            return method.bind(self)
        raise LoxRuntimeError(name, "Undefined property '%s'." % name.lexeme)

    def set(self, name: Token, value: object):
        self.fields[name.lexeme] = value

    def __str__(self) -> str:
        return self.klass.name + " instance"
