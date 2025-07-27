"""Prints an expression in Lisp style, like (* (- 1.0) (group 2.0)), for the parse command."""
from . import ast, numbers


def print_expr(expr: ast.Expr) -> str:
    match expr:
        case ast.Binary(left, operator, right) | ast.Logical(left, operator, right):
            return _wrap(operator.lexeme, left, right)
        case ast.Grouping(inner):
            return _wrap("group", inner)
        case ast.Unary(operator, right):
            return _wrap(operator.lexeme, right)
        case ast.Literal(value):
            if value is None:
                return "nil"
            if value is True or value is False:
                return "true" if value else "false"
            if isinstance(value, float):
                return numbers.literal(value)
            return value
        case ast.Variable(name):
            return name.lexeme
        case ast.Assign(name, value):
            return _wrap("= " + name.lexeme, value)
        case ast.Call(callee, _, arguments):
            return "(call " + print_expr(callee) + "".join(" " + print_expr(a) for a in arguments) + ")"
        case ast.Get(obj, name):
            return "(. %s %s)" % (print_expr(obj), name.lexeme)
        case ast.Set(obj, name, value):
            return "(= %s %s %s)" % (print_expr(obj), name.lexeme, print_expr(value))
        case ast.This():
            return "this"
        case ast.Super(_, method):
            return "(super %s)" % method.lexeme
    raise TypeError("unexpected node %r" % expr)


def _wrap(name: str, *parts: ast.Expr) -> str:
    return "(" + name + "".join(" " + print_expr(p) for p in parts) + ")"
