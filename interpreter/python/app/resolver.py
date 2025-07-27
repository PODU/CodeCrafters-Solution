"""Runs once over the program before it executes.

For every variable use it works out how many scopes out its declaration lives, so a closure keeps
seeing the variable it closed over even if a same-named one appears later. It also catches mistakes
like returning from top-level code.
"""
from enum import Enum, auto

from . import ast
from .reporter import Reporter
from .tokens import Token


class FunctionKind(Enum):
    NONE = auto()
    FUNCTION = auto()
    METHOD = auto()
    INITIALIZER = auto()


class ClassKind(Enum):
    NONE = auto()
    CLASS = auto()
    SUBCLASS = auto()


class Resolver:
    def __init__(self, interpreter, reporter: Reporter):
        self.interpreter = interpreter
        self.reporter = reporter
        # Each scope maps a name to whether its initializer has finished. Globals aren't tracked.
        self.scopes: list[dict[str, bool]] = []
        self.current_function = FunctionKind.NONE
        self.current_class = ClassKind.NONE

    def resolve(self, statements: list[ast.Stmt]):
        for statement in statements:
            self._stmt(statement)

    def _stmt(self, stmt: ast.Stmt):
        match stmt:
            case ast.Block(statements):
                self._begin_scope()
                self.resolve(statements)
                self._end_scope()
            case ast.Var(name, initializer):
                self._declare(name)
                if initializer is not None:
                    self._expr(initializer)
                self._define(name)
            case ast.Function(name):
                # Defined before the body is resolved, so a function can call itself.
                self._declare(name)
                self._define(name)
                self._function(stmt, FunctionKind.FUNCTION)
            case ast.Class():
                self._class(stmt)
            case ast.Expression(expression) | ast.Print(expression):
                self._expr(expression)
            case ast.If(condition, then_branch, else_branch):
                self._expr(condition)
                self._stmt(then_branch)
                if else_branch is not None:
                    self._stmt(else_branch)
            case ast.Return(keyword, value):
                if self.current_function == FunctionKind.NONE:
                    self.reporter.error(keyword, "Can't return from top-level code.")
                if value is not None:
                    if self.current_function == FunctionKind.INITIALIZER:
                        self.reporter.error(keyword, "Can't return a value from an initializer.")
                    self._expr(value)
            case ast.While(condition, body):
                self._expr(condition)
                self._stmt(body)

    def _class(self, stmt: ast.Class):
        enclosing_class = self.current_class
        self.current_class = ClassKind.CLASS
        self._declare(stmt.name)
        self._define(stmt.name)

        if stmt.superclass is not None:
            if stmt.name.lexeme == stmt.superclass.name.lexeme:
                self.reporter.error(stmt.superclass.name, "A class can't inherit from itself.")
            self.current_class = ClassKind.SUBCLASS
            self._expr(stmt.superclass)
            # Methods of a subclass sit inside an extra scope that holds "super".
            self._begin_scope()
            self.scopes[-1]["super"] = True

        self._begin_scope()
        self.scopes[-1]["this"] = True
        for method in stmt.methods:
            kind = FunctionKind.INITIALIZER if method.name.lexeme == "init" else FunctionKind.METHOD
            self._function(method, kind)
        self._end_scope()

        if stmt.superclass is not None:
            self._end_scope()
        self.current_class = enclosing_class

    def _function(self, function: ast.Function, kind: FunctionKind):
        enclosing_function = self.current_function
        self.current_function = kind
        self._begin_scope()
        for param in function.params:
            self._declare(param)
            self._define(param)
        self.resolve(function.body)
        self._end_scope()
        self.current_function = enclosing_function

    def _expr(self, expr: ast.Expr):
        match expr:
            case ast.Variable(name):
                if self.scopes and self.scopes[-1].get(name.lexeme) is False:
                    self.reporter.error(name, "Can't read local variable in its own initializer.")
                self._resolve_local(expr, name)
            case ast.Assign(name, value):
                self._expr(value)
                self._resolve_local(expr, name)
            case ast.Binary(left, _, right) | ast.Logical(left, _, right):
                self._expr(left)
                self._expr(right)
            case ast.Call(callee, _, arguments):
                self._expr(callee)
                for argument in arguments:
                    self._expr(argument)
            case ast.Get(obj):
                self._expr(obj)
            case ast.Set(obj, _, value):
                self._expr(value)
                self._expr(obj)
            case ast.Grouping(inner):
                self._expr(inner)
            case ast.Unary(_, right):
                self._expr(right)
            case ast.Literal():
                pass
            case ast.This(keyword):
                if self.current_class == ClassKind.NONE:
                    self.reporter.error(keyword, "Can't use 'this' outside of a class.")
                else:
                    self._resolve_local(expr, keyword)
            case ast.Super(keyword):
                if self.current_class == ClassKind.NONE:
                    self.reporter.error(keyword, "Can't use 'super' outside of a class.")
                elif self.current_class != ClassKind.SUBCLASS:
                    self.reporter.error(keyword, "Can't use 'super' in a class with no superclass.")
                else:
                    self._resolve_local(expr, keyword)

    def _resolve_local(self, expr: ast.Expr, name: Token):
        """Tells the interpreter how many scopes out the name lives. Nothing found means it's a global."""
        for depth, scope in enumerate(reversed(self.scopes)):
            if name.lexeme in scope:
                self.interpreter.resolve(expr, depth)
                return

    def _begin_scope(self):
        self.scopes.append({})

    def _end_scope(self):
        self.scopes.pop()

    def _declare(self, name: Token):
        """Declared but not ready yet, so its own initializer can't read it."""
        if not self.scopes:
            return
        scope = self.scopes[-1]
        if name.lexeme in scope:
            self.reporter.error(name, "Already a variable with this name in this scope.")
        scope[name.lexeme] = False

    def _define(self, name: Token):
        if self.scopes:
            self.scopes[-1][name.lexeme] = True
