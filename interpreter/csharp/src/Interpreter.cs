namespace Lox;

/// <summary>Walks the syntax tree and runs it.</summary>
sealed class Interpreter
{
    private readonly LoxEnvironment globals = new();
    private readonly TextWriter output;
    private LoxEnvironment environment;

    // Keyed by node identity, not equality: two identical "a" expressions on the
    // same line are equal records, but they can live in different scopes.
    private readonly Dictionary<Expr, int> localDepths = new(ReferenceEqualityComparer.Instance);

    public Interpreter(TextWriter output)
    {
        this.output = output;
        environment = globals;
        globals.Define("clock", new NativeFunction(0, _ => DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() / 1000.0));
    }

    public void Execute(List<Stmt> program)
    {
        foreach (Stmt statement in program)
        {
            Execute(statement);
        }
    }

    /// <summary>Called by the resolver for every variable that isn't a global.</summary>
    public void Resolve(Expr expr, int depth) => localDepths[expr] = depth;

    /// <summary>Runs one statement. Non-null when a return statement ran, carrying its value out to the call.</summary>
    private ReturnValue? Execute(Stmt stmt)
    {
        switch (stmt)
        {
            case Stmt.Expression expression:
                Evaluate(expression.Value);
                return null;
            case Stmt.Print print:
                output.WriteLine(Stringify(Evaluate(print.Value)));
                return null;
            case Stmt.Var varStmt:
                environment.Define(varStmt.Name.Lexeme,
                    varStmt.Initializer is null ? null : Evaluate(varStmt.Initializer));
                return null;
            case Stmt.Block block:
                return ExecuteBlock(block.Statements, new LoxEnvironment(environment));
            case Stmt.If ifStmt:
                if (IsTruthy(Evaluate(ifStmt.Condition)))
                {
                    return Execute(ifStmt.ThenBranch);
                }
                return ifStmt.ElseBranch is null ? null : Execute(ifStmt.ElseBranch);
            case Stmt.While whileStmt:
                while (IsTruthy(Evaluate(whileStmt.Condition)))
                {
                    ReturnValue? returned = Execute(whileStmt.Body);
                    if (returned is not null)
                    {
                        return returned;
                    }
                }
                return null;
            case Stmt.Function function:
                environment.Define(function.Name.Lexeme, new LoxFunction(function, environment, false));
                return null;
            case Stmt.Return returnStmt:
                return new ReturnValue(returnStmt.Value is null ? null : Evaluate(returnStmt.Value));
            case Stmt.Class classStmt:
                DefineClass(classStmt);
                return null;
            default:
                throw new InvalidOperationException($"Unknown statement {stmt.GetType().Name}");
        }
    }

    public ReturnValue? ExecuteBlock(List<Stmt> statements, LoxEnvironment scope)
    {
        LoxEnvironment previous = environment;
        try
        {
            environment = scope;
            foreach (Stmt statement in statements)
            {
                ReturnValue? returned = Execute(statement);
                if (returned is not null)
                {
                    return returned;
                }
            }
            return null;
        }
        finally
        {
            environment = previous; // also on runtime errors, which unwind through here
        }
    }

    private void DefineClass(Stmt.Class classStmt)
    {
        LoxClass? superclass = null;
        if (classStmt.Superclass is not null)
        {
            if (Evaluate(classStmt.Superclass) is not LoxClass superValue)
            {
                throw new RuntimeError(classStmt.Superclass.Name, "Superclass must be a class.");
            }
            superclass = superValue;
        }

        environment.Define(classStmt.Name.Lexeme, null);
        if (superclass is not null)
        {
            // Matches the extra scope the resolver made, so "super" sits where it expects.
            environment = new LoxEnvironment(environment);
            environment.Define("super", superclass);
        }

        var methods = new Dictionary<string, LoxFunction>();
        foreach (Stmt.Function method in classStmt.Methods)
        {
            methods[method.Name.Lexeme] = new LoxFunction(method, environment, method.Name.Lexeme == "init");
        }
        var loxClass = new LoxClass(classStmt.Name.Lexeme, superclass, methods);

        if (superclass is not null)
        {
            environment = environment.Enclosing!;
        }
        environment.Assign(classStmt.Name, loxClass);
    }

    public object? Evaluate(Expr expr) => expr switch
    {
        Expr.Literal literal => literal.Value,
        Expr.Grouping grouping => Evaluate(grouping.Inner),
        Expr.Unary unary => EvaluateUnary(unary),
        Expr.Binary binary => EvaluateBinary(binary),
        Expr.Logical logical => EvaluateLogical(logical),
        Expr.Variable variable => LookUp(variable.Name, variable),
        Expr.Assign assign => EvaluateAssign(assign),
        Expr.Call call => EvaluateCall(call),
        Expr.Get get => EvaluateGet(get),
        Expr.Set set => EvaluateSet(set),
        Expr.This thisExpr => LookUp(thisExpr.Keyword, thisExpr),
        Expr.Super superExpr => EvaluateSuper(superExpr),
        _ => throw new InvalidOperationException($"Unknown expression {expr.GetType().Name}"),
    };

    /// <summary>Short-circuits, and hands back the operand itself rather than true or false.</summary>
    private object? EvaluateLogical(Expr.Logical logical)
    {
        object? left = Evaluate(logical.Left);
        bool isOr = logical.Operator.Type == TokenType.OR;
        return isOr == IsTruthy(left) ? left : Evaluate(logical.Right);
    }

    private object? EvaluateAssign(Expr.Assign assign)
    {
        object? value = Evaluate(assign.Value);
        if (localDepths.TryGetValue(assign, out int depth))
        {
            environment.AssignAt(depth, assign.Name, value);
        }
        else
        {
            globals.Assign(assign.Name, value);
        }
        return value;
    }

    private object? EvaluateGet(Expr.Get get)
    {
        if (Evaluate(get.Obj) is LoxInstance instance)
        {
            return instance.Get(get.Name);
        }
        throw new RuntimeError(get.Name, "Only instances have properties.");
    }

    private object? EvaluateSet(Expr.Set set)
    {
        // The object is checked before the value is evaluated.
        if (Evaluate(set.Obj) is not LoxInstance instance)
        {
            throw new RuntimeError(set.Name, "Only instances have fields.");
        }
        object? value = Evaluate(set.Value);
        instance.Set(set.Name, value);
        return value;
    }

    private object? EvaluateUnary(Expr.Unary unary)
    {
        object? right = Evaluate(unary.Right);
        if (unary.Operator.Type == TokenType.BANG)
        {
            return !IsTruthy(right);
        }
        return -CheckNumber(unary.Operator, right, "Operand must be a number.");
    }

    private object? EvaluateBinary(Expr.Binary binary)
    {
        object? left = Evaluate(binary.Left);
        object? right = Evaluate(binary.Right);
        Token op = binary.Operator;

        switch (op.Type)
        {
            case TokenType.PLUS:
                if (left is double x && right is double y)
                {
                    return x + y;
                }
                if (left is string s && right is string t)
                {
                    return s + t;
                }
                throw new RuntimeError(op, "Operands must be two numbers or two strings.");
            case TokenType.EQUAL_EQUAL:
                return IsEqual(left, right);
            case TokenType.BANG_EQUAL:
                return !IsEqual(left, right);
        }

        // Everything else needs two numbers.
        double a = CheckNumber(op, left, "Operands must be numbers.");
        double b = CheckNumber(op, right, "Operands must be numbers.");
        switch (op.Type)
        {
            case TokenType.MINUS: return a - b;
            case TokenType.STAR: return a * b;
            case TokenType.SLASH: return a / b; // dividing by zero gives infinity, as with any double
            case TokenType.GREATER: return a > b;
            case TokenType.GREATER_EQUAL: return a >= b;
            case TokenType.LESS: return a < b;
            case TokenType.LESS_EQUAL: return a <= b;
            default: throw new InvalidOperationException($"Unexpected binary operator {op.Lexeme}");
        }
    }

    private object? EvaluateCall(Expr.Call call)
    {
        object? callee = Evaluate(call.Callee);
        var arguments = new List<object?>(call.Arguments.Count);
        foreach (Expr argument in call.Arguments)
        {
            arguments.Add(Evaluate(argument));
        }

        if (callee is not ILoxCallable function)
        {
            throw new RuntimeError(call.Paren, "Can only call functions and classes.");
        }
        if (arguments.Count != function.Arity)
        {
            throw new RuntimeError(call.Paren, $"Expected {function.Arity} arguments but got {arguments.Count}.");
        }
        return function.Call(this, arguments);
    }

    private object? EvaluateSuper(Expr.Super superExpr)
    {
        int depth = localDepths[superExpr];
        var superclass = (LoxClass)environment.GetAt(depth, "super")!;
        // "this" always lives one scope inside the scope that holds "super".
        var instance = (LoxInstance)environment.GetAt(depth - 1, "this")!;
        LoxFunction? method = superclass.FindMethod(superExpr.Method.Lexeme);
        if (method is null)
        {
            throw new RuntimeError(superExpr.Method, $"Undefined property '{superExpr.Method.Lexeme}'.");
        }
        return method.Bind(instance);
    }

    private object? LookUp(Token name, Expr expr) =>
        localDepths.TryGetValue(expr, out int depth) ? environment.GetAt(depth, name.Lexeme) : globals.Get(name);

    /// <summary>Only false and nil are falsey. Everything else, including 0 and "", is true.</summary>
    private static bool IsTruthy(object? value) => value switch
    {
        null => false,
        bool flag => flag,
        _ => true,
    };

    private static bool IsEqual(object? a, object? b)
    {
        if (a is null)
        {
            return b is null;
        }
        // Compare numbers with ==, not Equals, so -0 == 0 and NaN != NaN as IEEE 754 says.
        if (a is double x && b is double y)
        {
            return x == y;
        }
        return a.Equals(b);
    }

    private static double CheckNumber(Token op, object? operand, string message)
    {
        if (operand is double value)
        {
            return value;
        }
        throw new RuntimeError(op, message);
    }

    public static string Stringify(object? value) => value switch
    {
        null => "nil",
        double number => Numbers.Plain(number),
        bool flag => flag ? "true" : "false",
        _ => value.ToString() ?? "",
    };
}
