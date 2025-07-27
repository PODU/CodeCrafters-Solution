"""Walks the syntax tree and runs it."""
import math

from . import ast, numbers
from .reporter import LoxRuntimeError
from .runtime import Clock, Environment, LoxCallable, LoxClass, LoxFunction, LoxInstance, ReturnValue
from .tokens import Token, TokenType as T


def is_truthy(value: object) -> bool:
    """Only false and nil are falsey. Everything else, including 0 and "", is true."""
    return not (value is None or value is False)


def is_equal(a: object, b: object) -> bool:
    # Python would say True == 1.0, so compare the types first. Numbers use IEEE ==, so NaN != NaN.
    if type(a) is not type(b):
        return False
    if isinstance(a, (float, str, bool)) or a is None:
        return a == b
    return a is b


def stringify(value: object) -> str:
    if value is None:
        return "nil"
    if value is True or value is False:
        return "true" if value else "false"
    if isinstance(value, float):
        return numbers.plain(value)
    return str(value)


class Interpreter:
    def __init__(self, out: list[str]):
        self.out = out  # printed lines, written by main once the program ends
        self.globals = Environment()
        self.environment = self.globals
        # Keyed by node identity: two identical "a" expressions can live in different scopes.
        self.local_depths: dict[ast.Expr, int] = {}
        self.globals.define("clock", Clock())

    def resolve(self, expr: ast.Expr, depth: int):
        """Called by the resolver for every variable that isn't a global."""
        self.local_depths[expr] = depth

    def execute_all(self, statements: list[ast.Stmt]):
        for statement in statements:
            self.execute(statement)

    def execute(self, stmt: ast.Stmt):
        match stmt:
            case ast.Expression(expression):
                self.evaluate(expression)
            case ast.Print(expression):
                self.out.append(stringify(self.evaluate(expression)))
            case ast.Var(name, initializer):
                value = None if initializer is None else self.evaluate(initializer)
                self.environment.define(name.lexeme, value)
            case ast.Block(statements):
                self.execute_block(statements, Environment(self.environment))
            case ast.If(condition, then_branch, else_branch):
                if is_truthy(self.evaluate(condition)):
                    self.execute(then_branch)
                elif else_branch is not None:
                    self.execute(else_branch)
            case ast.While(condition, body):
                while is_truthy(self.evaluate(condition)):
                    self.execute(body)
            case ast.Function(name):
                self.environment.define(name.lexeme, LoxFunction(stmt, self.environment, False))
            case ast.Return(_, value):
                raise ReturnValue(None if value is None else self.evaluate(value))
            case ast.Class():
                self._define_class(stmt)

    def execute_block(self, statements: list[ast.Stmt], scope: Environment):
        previous = self.environment
        try:
            self.environment = scope
            for statement in statements:
                self.execute(statement)
        finally:
            self.environment = previous  # also on errors and returns, which unwind through here

    def _define_class(self, stmt: ast.Class):
        superclass = None
        if stmt.superclass is not None:
            superclass = self.evaluate(stmt.superclass)
            if not isinstance(superclass, LoxClass):
                raise LoxRuntimeError(stmt.superclass.name, "Superclass must be a class.")

        self.environment.define(stmt.name.lexeme, None)
        if superclass is not None:
            # Matches the extra scope the resolver made, so "super" sits where it expects.
            self.environment = Environment(self.environment)
            self.environment.define("super", superclass)

        methods = {method.name.lexeme: LoxFunction(method, self.environment, method.name.lexeme == "init")
                   for method in stmt.methods}
        klass = LoxClass(stmt.name.lexeme, superclass, methods)

        if superclass is not None:
            self.environment = self.environment.enclosing
        self.environment.assign(stmt.name, klass)

    def evaluate(self, expr: ast.Expr) -> object:
        match expr:
            case ast.Literal(value):
                return value
            case ast.Grouping(inner):
                return self.evaluate(inner)
            case ast.Unary(operator, right):
                value = self.evaluate(right)
                if operator.type == T.BANG:
                    return not is_truthy(value)
                return -self._number(operator, value, "Operand must be a number.")
            case ast.Binary():
                return self._binary(expr)
            case ast.Logical(left, operator, right):
                # Short-circuits, and hands back the operand itself rather than true or false.
                value = self.evaluate(left)
                if (operator.type == T.OR) == is_truthy(value):
                    return value
                return self.evaluate(right)
            case ast.Variable(name):
                return self._look_up(name, expr)
            case ast.Assign(name, value_expr):
                value = self.evaluate(value_expr)
                depth = self.local_depths.get(expr)
                if depth is not None:
                    self.environment.assign_at(depth, name, value)
                else:
                    self.globals.assign(name, value)
                return value
            case ast.Call():
                return self._call(expr)
            case ast.Get(obj_expr, name):
                obj = self.evaluate(obj_expr)
                if isinstance(obj, LoxInstance):
                    return obj.get(name)
                raise LoxRuntimeError(name, "Only instances have properties.")
            case ast.Set(obj_expr, name, value_expr):
                obj = self.evaluate(obj_expr)
                if not isinstance(obj, LoxInstance):
                    raise LoxRuntimeError(name, "Only instances have fields.")
                value = self.evaluate(value_expr)
                obj.set(name, value)
                return value
            case ast.This(keyword):
                return self._look_up(keyword, expr)
            case ast.Super(_, method):
                depth = self.local_depths[expr]
                superclass = self.environment.get_at(depth, "super")
                # "this" always lives one scope inside the scope that holds "super".
                instance = self.environment.get_at(depth - 1, "this")
                found = superclass.find_method(method.lexeme)
                if found is None:
                    raise LoxRuntimeError(method, "Undefined property '%s'." % method.lexeme)
                return found.bind(instance)
        raise TypeError("unexpected node %r" % expr)

    def _binary(self, expr: ast.Binary) -> object:
        left = self.evaluate(expr.left)
        right = self.evaluate(expr.right)
        operator = expr.operator
        kind = operator.type

        if kind == T.PLUS:
            if isinstance(left, float) and isinstance(right, float):
                return left + right
            if isinstance(left, str) and isinstance(right, str):
                return left + right
            raise LoxRuntimeError(operator, "Operands must be two numbers or two strings.")
        if kind == T.EQUAL_EQUAL:
            return is_equal(left, right)
        if kind == T.BANG_EQUAL:
            return not is_equal(left, right)

        a = self._number(operator, left, "Operands must be numbers.")
        b = self._number(operator, right, "Operands must be numbers.")
        if kind == T.MINUS:
            return a - b
        if kind == T.STAR:
            return a * b
        if kind == T.SLASH:
            return _divide(a, b)
        if kind == T.GREATER:
            return a > b
        if kind == T.GREATER_EQUAL:
            return a >= b
        if kind == T.LESS:
            return a < b
        if kind == T.LESS_EQUAL:
            return a <= b
        raise AssertionError("unexpected binary operator " + operator.lexeme)

    def _call(self, expr: ast.Call) -> object:
        callee = self.evaluate(expr.callee)
        arguments = [self.evaluate(argument) for argument in expr.arguments]
        if not isinstance(callee, LoxCallable):
            raise LoxRuntimeError(expr.paren, "Can only call functions and classes.")
        if len(arguments) != callee.arity():
            raise LoxRuntimeError(expr.paren, "Expected %d arguments but got %d." % (callee.arity(), len(arguments)))
        return callee.call(self, arguments)

    def _look_up(self, name: Token, expr: ast.Expr) -> object:
        depth = self.local_depths.get(expr)
        return self.environment.get_at(depth, name.lexeme) if depth is not None else self.globals.get(name)

    @staticmethod
    def _number(operator: Token, operand: object, message: str) -> float:
        if isinstance(operand, float):
            return operand
        raise LoxRuntimeError(operator, message)


def _divide(a: float, b: float) -> float:
    """Python raises on division by zero; Lox follows IEEE 754 and gives infinity or NaN."""
    if b != 0:
        return a / b
    if a == 0 or a != a:
        return float("nan")
    negative = (a < 0) != (math.copysign(1.0, b) < 0)
    return float("-inf") if negative else float("inf")
