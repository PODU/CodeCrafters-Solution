"""A recursive descent parser: one method per grammar rule, from lowest precedence (assignment) down to primary.

After an error it skips ahead to the next statement, so one mistake doesn't hide the others.
"""
from typing import Optional

from . import ast
from .reporter import Reporter
from .tokens import Token, TokenType as T

MAX_ARGUMENTS = 255


class ParseError(Exception):
    pass


class Parser:
    def __init__(self, tokens: list[Token], reporter: Reporter):
        self.tokens = tokens
        self.reporter = reporter
        self.current = 0

    def parse_expression(self) -> Optional[ast.Expr]:
        """For the parse and evaluate commands, where the input is one expression. None after an error."""
        try:
            return self._expression()
        except ParseError:
            return None

    def parse_program(self) -> list[ast.Stmt]:
        statements = []
        while not self._at_end():
            statement = self._declaration()
            if statement is not None:
                statements.append(statement)
        return statements

    def _declaration(self) -> Optional[ast.Stmt]:
        try:
            if self._match(T.CLASS):
                return self._class_declaration()
            if self._match(T.FUN):
                return self._function("function")
            if self._match(T.VAR):
                return self._var_declaration()
            return self._statement()
        except ParseError:
            self._synchronize()
            return None

    def _class_declaration(self) -> ast.Stmt:
        name = self._consume(T.IDENTIFIER, "Expect class name.")
        superclass = None
        if self._match(T.LESS):
            self._consume(T.IDENTIFIER, "Expect superclass name.")
            superclass = ast.Variable(self._previous())
        self._consume(T.LEFT_BRACE, "Expect '{' before class body.")
        methods = []
        while not self._check(T.RIGHT_BRACE) and not self._at_end():
            methods.append(self._function("method"))
        self._consume(T.RIGHT_BRACE, "Expect '}' after class body.")
        return ast.Class(name, superclass, methods)

    def _function(self, kind: str) -> ast.Function:
        name = self._consume(T.IDENTIFIER, "Expect %s name." % kind)
        self._consume(T.LEFT_PAREN, "Expect '(' after %s name." % kind)
        parameters = []
        if not self._check(T.RIGHT_PAREN):
            while True:
                if len(parameters) >= MAX_ARGUMENTS:
                    self._error(self._peek(), "Can't have more than 255 parameters.")
                parameters.append(self._consume(T.IDENTIFIER, "Expect parameter name."))
                if not self._match(T.COMMA):
                    break
        self._consume(T.RIGHT_PAREN, "Expect ')' after parameters.")
        self._consume(T.LEFT_BRACE, "Expect '{' before %s body." % kind)
        return ast.Function(name, parameters, self._block())

    def _var_declaration(self) -> ast.Stmt:
        name = self._consume(T.IDENTIFIER, "Expect variable name.")
        initializer = self._expression() if self._match(T.EQUAL) else None
        self._consume(T.SEMICOLON, "Expect ';' after variable declaration.")
        return ast.Var(name, initializer)

    def _statement(self) -> ast.Stmt:
        if self._match(T.FOR):
            return self._for_statement()
        if self._match(T.IF):
            return self._if_statement()
        if self._match(T.PRINT):
            value = self._expression()
            self._consume(T.SEMICOLON, "Expect ';' after value.")
            return ast.Print(value)
        if self._match(T.RETURN):
            return self._return_statement()
        if self._match(T.WHILE):
            self._consume(T.LEFT_PAREN, "Expect '(' after 'while'.")
            condition = self._expression()
            self._consume(T.RIGHT_PAREN, "Expect ')' after condition.")
            return ast.While(condition, self._statement())
        if self._match(T.LEFT_BRACE):
            return ast.Block(self._block())
        expression = self._expression()
        self._consume(T.SEMICOLON, "Expect ';' after expression.")
        return ast.Expression(expression)

    def _for_statement(self) -> ast.Stmt:
        """There's no for loop at runtime. It becomes a while loop wrapped in a block."""
        self._consume(T.LEFT_PAREN, "Expect '(' after 'for'.")
        if self._match(T.SEMICOLON):
            initializer = None
        elif self._match(T.VAR):
            initializer = self._var_declaration()
        else:
            expression = self._expression()
            self._consume(T.SEMICOLON, "Expect ';' after expression.")
            initializer = ast.Expression(expression)

        condition = ast.Literal(True) if self._check(T.SEMICOLON) else self._expression()
        self._consume(T.SEMICOLON, "Expect ';' after loop condition.")
        increment = None if self._check(T.RIGHT_PAREN) else self._expression()
        self._consume(T.RIGHT_PAREN, "Expect ')' after for clauses.")

        body = self._statement()
        if increment is not None:
            body = ast.Block([body, ast.Expression(increment)])
        loop = ast.While(condition, body)
        return loop if initializer is None else ast.Block([initializer, loop])

    def _if_statement(self) -> ast.Stmt:
        self._consume(T.LEFT_PAREN, "Expect '(' after 'if'.")
        condition = self._expression()
        self._consume(T.RIGHT_PAREN, "Expect ')' after if condition.")
        then_branch = self._statement()
        # An else belongs to the nearest if, which is what grabbing it right here does.
        else_branch = self._statement() if self._match(T.ELSE) else None
        return ast.If(condition, then_branch, else_branch)

    def _return_statement(self) -> ast.Stmt:
        keyword = self._previous()
        value = None if self._check(T.SEMICOLON) else self._expression()
        self._consume(T.SEMICOLON, "Expect ';' after return value.")
        return ast.Return(keyword, value)

    def _block(self) -> list[ast.Stmt]:
        statements = []
        while not self._check(T.RIGHT_BRACE) and not self._at_end():
            statement = self._declaration()
            if statement is not None:
                statements.append(statement)
        self._consume(T.RIGHT_BRACE, "Expect '}' after block.")
        return statements

    def _expression(self) -> ast.Expr:
        return self._assignment()

    def _assignment(self) -> ast.Expr:
        target = self._or()
        if self._match(T.EQUAL):
            equals = self._previous()
            value = self._assignment()  # right associative: a = b = c
            # Only after parsing the left side do we learn it was an assignment, so check it's assignable.
            if isinstance(target, ast.Variable):
                return ast.Assign(target.name, value)
            if isinstance(target, ast.Get):
                return ast.Set(target.object, target.name, value)
            self._error(equals, "Invalid assignment target.")
        return target

    def _or(self) -> ast.Expr:
        expr = self._and()
        while self._match(T.OR):
            operator = self._previous()
            expr = ast.Logical(expr, operator, self._and())
        return expr

    def _and(self) -> ast.Expr:
        expr = self._equality()
        while self._match(T.AND):
            operator = self._previous()
            expr = ast.Logical(expr, operator, self._equality())
        return expr

    def _binary(self, operand, *types: T) -> ast.Expr:
        expr = operand()
        while self._match(*types):
            operator = self._previous()
            expr = ast.Binary(expr, operator, operand())
        return expr

    def _equality(self) -> ast.Expr:
        return self._binary(self._comparison, T.BANG_EQUAL, T.EQUAL_EQUAL)

    def _comparison(self) -> ast.Expr:
        return self._binary(self._term, T.GREATER, T.GREATER_EQUAL, T.LESS, T.LESS_EQUAL)

    def _term(self) -> ast.Expr:
        return self._binary(self._factor, T.MINUS, T.PLUS)

    def _factor(self) -> ast.Expr:
        return self._binary(self._unary, T.SLASH, T.STAR)

    def _unary(self) -> ast.Expr:
        if self._match(T.BANG, T.MINUS):
            operator = self._previous()
            return ast.Unary(operator, self._unary())
        return self._call()

    def _call(self) -> ast.Expr:
        expr = self._primary()
        while True:
            if self._match(T.LEFT_PAREN):
                expr = self._finish_call(expr)
            elif self._match(T.DOT):
                expr = ast.Get(expr, self._consume(T.IDENTIFIER, "Expect property name after '.'."))
            else:
                return expr

    def _finish_call(self, callee: ast.Expr) -> ast.Expr:
        arguments = []
        if not self._check(T.RIGHT_PAREN):
            while True:
                if len(arguments) >= MAX_ARGUMENTS:
                    self._error(self._peek(), "Can't have more than 255 arguments.")
                arguments.append(self._expression())
                if not self._match(T.COMMA):
                    break
        paren = self._consume(T.RIGHT_PAREN, "Expect ')' after arguments.")
        return ast.Call(callee, paren, arguments)

    def _primary(self) -> ast.Expr:
        if self._match(T.FALSE):
            return ast.Literal(False)
        if self._match(T.TRUE):
            return ast.Literal(True)
        if self._match(T.NIL):
            return ast.Literal(None)
        if self._match(T.NUMBER, T.STRING):
            return ast.Literal(self._previous().literal)
        if self._match(T.SUPER):
            keyword = self._previous()
            self._consume(T.DOT, "Expect '.' after 'super'.")
            return ast.Super(keyword, self._consume(T.IDENTIFIER, "Expect superclass method name."))
        if self._match(T.THIS):
            return ast.This(self._previous())
        if self._match(T.IDENTIFIER):
            return ast.Variable(self._previous())
        if self._match(T.LEFT_PAREN):
            expr = self._expression()
            self._consume(T.RIGHT_PAREN, "Expect ')' after expression.")
            return ast.Grouping(expr)
        raise self._error(self._peek(), "Expect expression.")

    def _match(self, *types: T) -> bool:
        for type_ in types:
            if self._check(type_):
                self._advance()
                return True
        return False

    def _consume(self, type_: T, message: str) -> Token:
        if self._check(type_):
            return self._advance()
        raise self._error(self._peek(), message)

    def _check(self, type_: T) -> bool:
        return not self._at_end() and self._peek().type == type_

    def _advance(self) -> Token:
        if not self._at_end():
            self.current += 1
        return self._previous()

    def _at_end(self) -> bool:
        return self._peek().type == T.EOF

    def _peek(self) -> Token:
        return self.tokens[self.current]

    def _previous(self) -> Token:
        return self.tokens[self.current - 1]

    def _error(self, token: Token, message: str) -> ParseError:
        """Reports the error and hands back an exception, for the caller to raise if it needs to unwind."""
        self.reporter.error(token, message)
        return ParseError()

    def _synchronize(self):
        """Skips tokens until we're probably at the start of a fresh statement."""
        self._advance()
        while not self._at_end():
            if self._previous().type == T.SEMICOLON:
                return
            if self._peek().type in (T.CLASS, T.FUN, T.VAR, T.FOR, T.IF, T.WHILE, T.PRINT, T.RETURN):
                return
            self._advance()
