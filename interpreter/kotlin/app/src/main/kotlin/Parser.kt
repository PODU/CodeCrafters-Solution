/**
 * A recursive descent parser: one method per grammar rule, from lowest
 * precedence (assignment) down to the tightest (primary). After an error it
 * skips ahead to the next statement, so one mistake doesn't hide the others.
 */
class Parser(private val tokens: List<Token>, private val reporter: Reporter) {
    private class ParseError : RuntimeException(null, null, false, false)

    private var current = 0

    /** For the parse and evaluate commands, where the input is one expression. Null after an error. */
    fun parseExpression(): Expr? = try {
        expression()
    } catch (error: ParseError) {
        null
    }

    fun parseProgram(): List<Stmt> {
        val statements = ArrayList<Stmt>()
        while (!isAtEnd()) {
            declaration()?.let { statements.add(it) }
        }
        return statements
    }

    private fun declaration(): Stmt? = try {
        when {
            match(TokenType.CLASS) -> classDeclaration()
            match(TokenType.FUN) -> function("function")
            match(TokenType.VAR) -> varDeclaration()
            else -> statement()
        }
    } catch (error: ParseError) {
        synchronize()
        null
    }

    private fun classDeclaration(): Stmt {
        val name = consume(TokenType.IDENTIFIER, "Expect class name.")
        var superclass: Expr.Variable? = null
        if (match(TokenType.LESS)) {
            consume(TokenType.IDENTIFIER, "Expect superclass name.")
            superclass = Expr.Variable(previous())
        }

        consume(TokenType.LEFT_BRACE, "Expect '{' before class body.")
        val methods = ArrayList<Stmt.Function>()
        while (!check(TokenType.RIGHT_BRACE) && !isAtEnd()) {
            methods.add(function("method"))
        }
        consume(TokenType.RIGHT_BRACE, "Expect '}' after class body.")
        return Stmt.Class(name, superclass, methods)
    }

    private fun function(kind: String): Stmt.Function {
        val name = consume(TokenType.IDENTIFIER, "Expect $kind name.")
        consume(TokenType.LEFT_PAREN, "Expect '(' after $kind name.")
        val parameters = ArrayList<Token>()
        if (!check(TokenType.RIGHT_PAREN)) {
            do {
                if (parameters.size >= MAX_ARGUMENTS) {
                    error(peek(), "Can't have more than 255 parameters.")
                }
                parameters.add(consume(TokenType.IDENTIFIER, "Expect parameter name."))
            } while (match(TokenType.COMMA))
        }
        consume(TokenType.RIGHT_PAREN, "Expect ')' after parameters.")
        consume(TokenType.LEFT_BRACE, "Expect '{' before $kind body.")
        return Stmt.Function(name, parameters, block())
    }

    private fun varDeclaration(): Stmt {
        val name = consume(TokenType.IDENTIFIER, "Expect variable name.")
        val initializer = if (match(TokenType.EQUAL)) expression() else null
        consume(TokenType.SEMICOLON, "Expect ';' after variable declaration.")
        return Stmt.Var(name, initializer)
    }

    private fun statement(): Stmt {
        if (match(TokenType.FOR)) return forStatement()
        if (match(TokenType.IF)) return ifStatement()
        if (match(TokenType.PRINT)) {
            val value = expression()
            consume(TokenType.SEMICOLON, "Expect ';' after value.")
            return Stmt.Print(value)
        }
        if (match(TokenType.RETURN)) return returnStatement()
        if (match(TokenType.WHILE)) {
            consume(TokenType.LEFT_PAREN, "Expect '(' after 'while'.")
            val condition = expression()
            consume(TokenType.RIGHT_PAREN, "Expect ')' after condition.")
            return Stmt.While(condition, statement())
        }
        if (match(TokenType.LEFT_BRACE)) return Stmt.Block(block())
        val expression = expression()
        consume(TokenType.SEMICOLON, "Expect ';' after expression.")
        return Stmt.Expression(expression)
    }

    /** There's no for loop at runtime. It becomes a while loop wrapped in a block. */
    private fun forStatement(): Stmt {
        consume(TokenType.LEFT_PAREN, "Expect '(' after 'for'.")
        val initializer: Stmt? = when {
            match(TokenType.SEMICOLON) -> null
            match(TokenType.VAR) -> varDeclaration()
            else -> {
                val expression = expression()
                consume(TokenType.SEMICOLON, "Expect ';' after expression.")
                Stmt.Expression(expression)
            }
        }

        val condition = if (check(TokenType.SEMICOLON)) Expr.Literal(true) else expression()
        consume(TokenType.SEMICOLON, "Expect ';' after loop condition.")
        val increment = if (check(TokenType.RIGHT_PAREN)) null else expression()
        consume(TokenType.RIGHT_PAREN, "Expect ')' after for clauses.")

        var body = statement()
        if (increment != null) {
            body = Stmt.Block(listOf(body, Stmt.Expression(increment)))
        }
        val loop = Stmt.While(condition, body)
        return if (initializer == null) loop else Stmt.Block(listOf(initializer, loop))
    }

    private fun ifStatement(): Stmt {
        consume(TokenType.LEFT_PAREN, "Expect '(' after 'if'.")
        val condition = expression()
        consume(TokenType.RIGHT_PAREN, "Expect ')' after if condition.")
        val thenBranch = statement()
        // An else belongs to the nearest if, which is what grabbing it right here does.
        val elseBranch = if (match(TokenType.ELSE)) statement() else null
        return Stmt.If(condition, thenBranch, elseBranch)
    }

    private fun returnStatement(): Stmt {
        val keyword = previous()
        val value = if (check(TokenType.SEMICOLON)) null else expression()
        consume(TokenType.SEMICOLON, "Expect ';' after return value.")
        return Stmt.Return(keyword, value)
    }

    private fun block(): List<Stmt> {
        val statements = ArrayList<Stmt>()
        while (!check(TokenType.RIGHT_BRACE) && !isAtEnd()) {
            declaration()?.let { statements.add(it) }
        }
        consume(TokenType.RIGHT_BRACE, "Expect '}' after block.")
        return statements
    }

    // Expressions, from loosest to tightest binding.
    private fun expression(): Expr = assignment()

    private fun assignment(): Expr {
        val target = or()
        if (match(TokenType.EQUAL)) {
            val equals = previous()
            val value = assignment() // right associative: a = b = c
            // We only learn this was an assignment after parsing the left side, so check it's something assignable.
            when (target) {
                is Expr.Variable -> return Expr.Assign(target.name, value)
                is Expr.Get -> return Expr.Set(target.obj, target.name, value)
                else -> error(equals, "Invalid assignment target.")
            }
        }
        return target
    }

    private fun or(): Expr {
        var expr = and()
        while (match(TokenType.OR)) {
            val operator = previous()
            expr = Expr.Logical(expr, operator, and())
        }
        return expr
    }

    private fun and(): Expr {
        var expr = equality()
        while (match(TokenType.AND)) {
            val operator = previous()
            expr = Expr.Logical(expr, operator, equality())
        }
        return expr
    }

    private fun equality(): Expr {
        var expr = comparison()
        while (match(TokenType.BANG_EQUAL, TokenType.EQUAL_EQUAL)) {
            val operator = previous()
            expr = Expr.Binary(expr, operator, comparison())
        }
        return expr
    }

    private fun comparison(): Expr {
        var expr = term()
        while (match(TokenType.GREATER, TokenType.GREATER_EQUAL, TokenType.LESS, TokenType.LESS_EQUAL)) {
            val operator = previous()
            expr = Expr.Binary(expr, operator, term())
        }
        return expr
    }

    private fun term(): Expr {
        var expr = factor()
        while (match(TokenType.MINUS, TokenType.PLUS)) {
            val operator = previous()
            expr = Expr.Binary(expr, operator, factor())
        }
        return expr
    }

    private fun factor(): Expr {
        var expr = unary()
        while (match(TokenType.SLASH, TokenType.STAR)) {
            val operator = previous()
            expr = Expr.Binary(expr, operator, unary())
        }
        return expr
    }

    private fun unary(): Expr {
        if (match(TokenType.BANG, TokenType.MINUS)) {
            val operator = previous()
            return Expr.Unary(operator, unary())
        }
        return call()
    }

    private fun call(): Expr {
        var expr = primary()
        while (true) {
            expr = when {
                match(TokenType.LEFT_PAREN) -> finishCall(expr)
                match(TokenType.DOT) -> Expr.Get(expr, consume(TokenType.IDENTIFIER, "Expect property name after '.'."))
                else -> return expr
            }
        }
    }

    private fun finishCall(callee: Expr): Expr {
        val arguments = ArrayList<Expr>()
        if (!check(TokenType.RIGHT_PAREN)) {
            do {
                if (arguments.size >= MAX_ARGUMENTS) {
                    error(peek(), "Can't have more than 255 arguments.")
                }
                arguments.add(expression())
            } while (match(TokenType.COMMA))
        }
        val paren = consume(TokenType.RIGHT_PAREN, "Expect ')' after arguments.")
        return Expr.Call(callee, paren, arguments)
    }

    private fun primary(): Expr {
        if (match(TokenType.FALSE)) return Expr.Literal(false)
        if (match(TokenType.TRUE)) return Expr.Literal(true)
        if (match(TokenType.NIL)) return Expr.Literal(null)
        if (match(TokenType.NUMBER, TokenType.STRING)) return Expr.Literal(previous().literal)
        if (match(TokenType.SUPER)) {
            val keyword = previous()
            consume(TokenType.DOT, "Expect '.' after 'super'.")
            return Expr.Super(keyword, consume(TokenType.IDENTIFIER, "Expect superclass method name."))
        }
        if (match(TokenType.THIS)) return Expr.This(previous())
        if (match(TokenType.IDENTIFIER)) return Expr.Variable(previous())
        if (match(TokenType.LEFT_PAREN)) {
            val expr = expression()
            consume(TokenType.RIGHT_PAREN, "Expect ')' after expression.")
            return Expr.Grouping(expr)
        }
        throw error(peek(), "Expect expression.")
    }

    private fun match(vararg types: TokenType): Boolean {
        for (type in types) {
            if (check(type)) {
                advance()
                return true
            }
        }
        return false
    }

    private fun consume(type: TokenType, message: String): Token {
        if (check(type)) return advance()
        throw error(peek(), message)
    }

    private fun check(type: TokenType): Boolean = !isAtEnd() && peek().type == type

    private fun advance(): Token {
        if (!isAtEnd()) current++
        return previous()
    }

    private fun isAtEnd(): Boolean = peek().type == TokenType.EOF

    private fun peek(): Token = tokens[current]

    private fun previous(): Token = tokens[current - 1]

    /** Reports the error and hands back an exception, for the caller to throw if it needs to unwind. */
    private fun error(token: Token, message: String): ParseError {
        reporter.error(token, message)
        return ParseError()
    }

    /** Skips tokens until we're probably at the start of a fresh statement. */
    private fun synchronize() {
        advance()
        while (!isAtEnd()) {
            if (previous().type == TokenType.SEMICOLON) return
            when (peek().type) {
                TokenType.CLASS, TokenType.FUN, TokenType.VAR, TokenType.FOR,
                TokenType.IF, TokenType.WHILE, TokenType.PRINT, TokenType.RETURN -> return
                else -> advance()
            }
        }
    }

    private companion object {
        const val MAX_ARGUMENTS = 255
    }
}
