namespace Lox;

/// <summary>
/// A recursive descent parser: one method per grammar rule, from lowest
/// precedence (assignment) down to the tightest (primary). After an error it
/// skips ahead to the next statement, so one mistake doesn't hide the others.
/// </summary>
sealed class Parser(List<Token> tokens, Reporter reporter)
{
    private sealed class ParseError : Exception
    {
    }

    private const int MaxArguments = 255;

    private int current;

    /// <summary>For the parse and evaluate commands, where the input is one expression. Null after an error.</summary>
    public Expr? ParseExpression()
    {
        try
        {
            return Expression();
        }
        catch (ParseError)
        {
            return null;
        }
    }

    public List<Stmt> ParseProgram()
    {
        var statements = new List<Stmt>();
        while (!IsAtEnd())
        {
            Stmt? statement = Declaration();
            if (statement is not null)
            {
                statements.Add(statement);
            }
        }
        return statements;
    }

    private Stmt? Declaration()
    {
        try
        {
            if (Match(TokenType.CLASS))
            {
                return ClassDeclaration();
            }
            if (Match(TokenType.FUN))
            {
                return Function("function");
            }
            if (Match(TokenType.VAR))
            {
                return VarDeclaration();
            }
            return Statement();
        }
        catch (ParseError)
        {
            Synchronize();
            return null;
        }
    }

    private Stmt ClassDeclaration()
    {
        Token name = Consume(TokenType.IDENTIFIER, "Expect class name.");
        Expr.Variable? superclass = null;
        if (Match(TokenType.LESS))
        {
            Consume(TokenType.IDENTIFIER, "Expect superclass name.");
            superclass = new Expr.Variable(Previous());
        }

        Consume(TokenType.LEFT_BRACE, "Expect '{' before class body.");
        var methods = new List<Stmt.Function>();
        while (!Check(TokenType.RIGHT_BRACE) && !IsAtEnd())
        {
            methods.Add(Function("method"));
        }
        Consume(TokenType.RIGHT_BRACE, "Expect '}' after class body.");
        return new Stmt.Class(name, superclass, methods);
    }

    private Stmt.Function Function(string kind)
    {
        Token name = Consume(TokenType.IDENTIFIER, $"Expect {kind} name.");
        Consume(TokenType.LEFT_PAREN, $"Expect '(' after {kind} name.");
        var parameters = new List<Token>();
        if (!Check(TokenType.RIGHT_PAREN))
        {
            do
            {
                if (parameters.Count >= MaxArguments)
                {
                    Error(Peek(), "Can't have more than 255 parameters.");
                }
                parameters.Add(Consume(TokenType.IDENTIFIER, "Expect parameter name."));
            } while (Match(TokenType.COMMA));
        }
        Consume(TokenType.RIGHT_PAREN, "Expect ')' after parameters.");
        Consume(TokenType.LEFT_BRACE, $"Expect '{{' before {kind} body.");
        return new Stmt.Function(name, parameters, Block());
    }

    private Stmt VarDeclaration()
    {
        Token name = Consume(TokenType.IDENTIFIER, "Expect variable name.");
        Expr? initializer = Match(TokenType.EQUAL) ? Expression() : null;
        Consume(TokenType.SEMICOLON, "Expect ';' after variable declaration.");
        return new Stmt.Var(name, initializer);
    }

    private Stmt Statement()
    {
        if (Match(TokenType.FOR))
        {
            return ForStatement();
        }
        if (Match(TokenType.IF))
        {
            return IfStatement();
        }
        if (Match(TokenType.PRINT))
        {
            Expr value = Expression();
            Consume(TokenType.SEMICOLON, "Expect ';' after value.");
            return new Stmt.Print(value);
        }
        if (Match(TokenType.RETURN))
        {
            return ReturnStatement();
        }
        if (Match(TokenType.WHILE))
        {
            Consume(TokenType.LEFT_PAREN, "Expect '(' after 'while'.");
            Expr condition = Expression();
            Consume(TokenType.RIGHT_PAREN, "Expect ')' after condition.");
            return new Stmt.While(condition, Statement());
        }
        if (Match(TokenType.LEFT_BRACE))
        {
            return new Stmt.Block(Block());
        }
        Expr expression = Expression();
        Consume(TokenType.SEMICOLON, "Expect ';' after expression.");
        return new Stmt.Expression(expression);
    }

    /// <summary>There's no for loop at runtime. It becomes a while loop wrapped in a block.</summary>
    private Stmt ForStatement()
    {
        Consume(TokenType.LEFT_PAREN, "Expect '(' after 'for'.");
        Stmt? initializer;
        if (Match(TokenType.SEMICOLON))
        {
            initializer = null;
        }
        else if (Match(TokenType.VAR))
        {
            initializer = VarDeclaration();
        }
        else
        {
            Expr initExpression = Expression();
            Consume(TokenType.SEMICOLON, "Expect ';' after expression.");
            initializer = new Stmt.Expression(initExpression);
        }

        Expr condition = Check(TokenType.SEMICOLON) ? new Expr.Literal(true) : Expression();
        Consume(TokenType.SEMICOLON, "Expect ';' after loop condition.");
        Expr? increment = Check(TokenType.RIGHT_PAREN) ? null : Expression();
        Consume(TokenType.RIGHT_PAREN, "Expect ')' after for clauses.");

        Stmt body = Statement();
        if (increment is not null)
        {
            body = new Stmt.Block(new List<Stmt> { body, new Stmt.Expression(increment) });
        }
        Stmt loop = new Stmt.While(condition, body);
        return initializer is null ? loop : new Stmt.Block(new List<Stmt> { initializer, loop });
    }

    private Stmt IfStatement()
    {
        Consume(TokenType.LEFT_PAREN, "Expect '(' after 'if'.");
        Expr condition = Expression();
        Consume(TokenType.RIGHT_PAREN, "Expect ')' after if condition.");
        Stmt thenBranch = Statement();
        // An else belongs to the nearest if, which is what grabbing it right here does.
        Stmt? elseBranch = Match(TokenType.ELSE) ? Statement() : null;
        return new Stmt.If(condition, thenBranch, elseBranch);
    }

    private Stmt ReturnStatement()
    {
        Token keyword = Previous();
        Expr? value = Check(TokenType.SEMICOLON) ? null : Expression();
        Consume(TokenType.SEMICOLON, "Expect ';' after return value.");
        return new Stmt.Return(keyword, value);
    }

    private List<Stmt> Block()
    {
        var statements = new List<Stmt>();
        while (!Check(TokenType.RIGHT_BRACE) && !IsAtEnd())
        {
            Stmt? statement = Declaration();
            if (statement is not null)
            {
                statements.Add(statement);
            }
        }
        Consume(TokenType.RIGHT_BRACE, "Expect '}' after block.");
        return statements;
    }

    // Expressions, from loosest to tightest.

    private Expr Expression() => Assignment();

    private Expr Assignment()
    {
        Expr target = Or();
        if (Match(TokenType.EQUAL))
        {
            Token equals = Previous();
            Expr value = Assignment(); // right associative: a = b = c
            // We only learn this was an assignment after parsing the left side, so check it's something assignable.
            if (target is Expr.Variable variable)
            {
                return new Expr.Assign(variable.Name, value);
            }
            if (target is Expr.Get get)
            {
                return new Expr.Set(get.Obj, get.Name, value);
            }
            Error(equals, "Invalid assignment target.");
        }
        return target;
    }

    private Expr Or()
    {
        Expr expr = And();
        while (Match(TokenType.OR))
        {
            Token op = Previous();
            expr = new Expr.Logical(expr, op, And());
        }
        return expr;
    }

    private Expr And()
    {
        Expr expr = Equality();
        while (Match(TokenType.AND))
        {
            Token op = Previous();
            expr = new Expr.Logical(expr, op, Equality());
        }
        return expr;
    }

    private Expr Equality()
    {
        Expr expr = Comparison();
        while (Match(TokenType.BANG_EQUAL, TokenType.EQUAL_EQUAL))
        {
            Token op = Previous();
            expr = new Expr.Binary(expr, op, Comparison());
        }
        return expr;
    }

    private Expr Comparison()
    {
        Expr expr = Term();
        while (Match(TokenType.GREATER, TokenType.GREATER_EQUAL, TokenType.LESS, TokenType.LESS_EQUAL))
        {
            Token op = Previous();
            expr = new Expr.Binary(expr, op, Term());
        }
        return expr;
    }

    private Expr Term()
    {
        Expr expr = Factor();
        while (Match(TokenType.MINUS, TokenType.PLUS))
        {
            Token op = Previous();
            expr = new Expr.Binary(expr, op, Factor());
        }
        return expr;
    }

    private Expr Factor()
    {
        Expr expr = Unary();
        while (Match(TokenType.SLASH, TokenType.STAR))
        {
            Token op = Previous();
            expr = new Expr.Binary(expr, op, Unary());
        }
        return expr;
    }

    private Expr Unary()
    {
        if (Match(TokenType.BANG, TokenType.MINUS))
        {
            Token op = Previous();
            return new Expr.Unary(op, Unary());
        }
        return Call();
    }

    private Expr Call()
    {
        Expr expr = Primary();
        while (true)
        {
            if (Match(TokenType.LEFT_PAREN))
            {
                expr = FinishCall(expr);
            }
            else if (Match(TokenType.DOT))
            {
                expr = new Expr.Get(expr, Consume(TokenType.IDENTIFIER, "Expect property name after '.'."));
            }
            else
            {
                return expr;
            }
        }
    }

    private Expr FinishCall(Expr callee)
    {
        var arguments = new List<Expr>();
        if (!Check(TokenType.RIGHT_PAREN))
        {
            do
            {
                if (arguments.Count >= MaxArguments)
                {
                    Error(Peek(), "Can't have more than 255 arguments.");
                }
                arguments.Add(Expression());
            } while (Match(TokenType.COMMA));
        }
        Token paren = Consume(TokenType.RIGHT_PAREN, "Expect ')' after arguments.");
        return new Expr.Call(callee, paren, arguments);
    }

    private Expr Primary()
    {
        if (Match(TokenType.FALSE))
        {
            return new Expr.Literal(false);
        }
        if (Match(TokenType.TRUE))
        {
            return new Expr.Literal(true);
        }
        if (Match(TokenType.NIL))
        {
            return new Expr.Literal(null);
        }
        if (Match(TokenType.NUMBER, TokenType.STRING))
        {
            return new Expr.Literal(Previous().Literal);
        }
        if (Match(TokenType.SUPER))
        {
            Token keyword = Previous();
            Consume(TokenType.DOT, "Expect '.' after 'super'.");
            return new Expr.Super(keyword, Consume(TokenType.IDENTIFIER, "Expect superclass method name."));
        }
        if (Match(TokenType.THIS))
        {
            return new Expr.This(Previous());
        }
        if (Match(TokenType.IDENTIFIER))
        {
            return new Expr.Variable(Previous());
        }
        if (Match(TokenType.LEFT_PAREN))
        {
            Expr expr = Expression();
            Consume(TokenType.RIGHT_PAREN, "Expect ')' after expression.");
            return new Expr.Grouping(expr);
        }
        throw Error(Peek(), "Expect expression.");
    }

    private bool Match(params TokenType[] types)
    {
        foreach (TokenType type in types)
        {
            if (Check(type))
            {
                Advance();
                return true;
            }
        }
        return false;
    }

    private Token Consume(TokenType type, string message)
    {
        if (Check(type))
        {
            return Advance();
        }
        throw Error(Peek(), message);
    }

    private bool Check(TokenType type) => !IsAtEnd() && Peek().Type == type;

    private Token Advance()
    {
        if (!IsAtEnd())
        {
            current++;
        }
        return Previous();
    }

    private bool IsAtEnd() => Peek().Type == TokenType.EOF;

    private Token Peek() => tokens[current];

    private Token Previous() => tokens[current - 1];

    /// <summary>Reports the error and hands back an exception, for the caller to throw if it needs to unwind.</summary>
    private ParseError Error(Token token, string message)
    {
        reporter.Error(token, message);
        return new ParseError();
    }

    /// <summary>Skips tokens until we're probably at the start of a fresh statement.</summary>
    private void Synchronize()
    {
        Advance();
        while (!IsAtEnd())
        {
            if (Previous().Type == TokenType.SEMICOLON)
            {
                return;
            }
            switch (Peek().Type)
            {
                case TokenType.CLASS:
                case TokenType.FUN:
                case TokenType.VAR:
                case TokenType.FOR:
                case TokenType.IF:
                case TokenType.WHILE:
                case TokenType.PRINT:
                case TokenType.RETURN:
                    return;
                default:
                    Advance();
                    break;
            }
        }
    }
}
