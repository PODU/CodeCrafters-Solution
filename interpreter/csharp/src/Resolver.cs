namespace Lox;

/// <summary>
/// Runs once over the program before it executes. It works out, for every
/// variable use, how many scopes out its declaration lives, so a closure keeps
/// seeing the variable it closed over even if a same-named one appears later.
/// It also catches mistakes like returning from top-level code.
/// </summary>
sealed class Resolver(Interpreter interpreter, Reporter reporter)
{
    private enum FunctionKind { None, Function, Method, Initializer }

    private enum ClassKind { None, Class, Subclass }

    // Innermost scope last. Each scope maps a name to whether its initializer has finished. Globals aren't tracked.
    private readonly List<Dictionary<string, bool>> scopes = new();
    private FunctionKind currentFunction = FunctionKind.None;
    private ClassKind currentClass = ClassKind.None;

    public void Resolve(List<Stmt> statements)
    {
        foreach (Stmt statement in statements)
        {
            Resolve(statement);
        }
    }

    private void Resolve(Stmt stmt)
    {
        switch (stmt)
        {
            case Stmt.Block block:
                BeginScope();
                Resolve(block.Statements);
                EndScope();
                break;
            case Stmt.Var varStmt:
                Declare(varStmt.Name);
                if (varStmt.Initializer is not null)
                {
                    Resolve(varStmt.Initializer);
                }
                Define(varStmt.Name);
                break;
            case Stmt.Function function:
                // Defined before the body is resolved, so a function can call itself.
                Declare(function.Name);
                Define(function.Name);
                ResolveFunction(function, FunctionKind.Function);
                break;
            case Stmt.Class classStmt:
                ResolveClass(classStmt);
                break;
            case Stmt.Expression expression:
                Resolve(expression.Value);
                break;
            case Stmt.If ifStmt:
                Resolve(ifStmt.Condition);
                Resolve(ifStmt.ThenBranch);
                if (ifStmt.ElseBranch is not null)
                {
                    Resolve(ifStmt.ElseBranch);
                }
                break;
            case Stmt.Print print:
                Resolve(print.Value);
                break;
            case Stmt.Return returnStmt:
                if (currentFunction == FunctionKind.None)
                {
                    reporter.Error(returnStmt.Keyword, "Can't return from top-level code.");
                }
                if (returnStmt.Value is not null)
                {
                    if (currentFunction == FunctionKind.Initializer)
                    {
                        reporter.Error(returnStmt.Keyword, "Can't return a value from an initializer.");
                    }
                    Resolve(returnStmt.Value);
                }
                break;
            case Stmt.While whileStmt:
                Resolve(whileStmt.Condition);
                Resolve(whileStmt.Body);
                break;
            default:
                throw new InvalidOperationException($"Unknown statement {stmt.GetType().Name}");
        }
    }

    private void ResolveClass(Stmt.Class classStmt)
    {
        ClassKind enclosingClass = currentClass;
        currentClass = ClassKind.Class;
        Declare(classStmt.Name);
        Define(classStmt.Name);

        if (classStmt.Superclass is not null)
        {
            if (classStmt.Name.Lexeme == classStmt.Superclass.Name.Lexeme)
            {
                reporter.Error(classStmt.Superclass.Name, "A class can't inherit from itself.");
            }
            currentClass = ClassKind.Subclass;
            Resolve(classStmt.Superclass);
            // Methods of a subclass sit inside an extra scope that holds "super".
            BeginScope();
            scopes[^1]["super"] = true;
        }

        BeginScope();
        scopes[^1]["this"] = true;
        foreach (Stmt.Function method in classStmt.Methods)
        {
            FunctionKind kind = method.Name.Lexeme == "init" ? FunctionKind.Initializer : FunctionKind.Method;
            ResolveFunction(method, kind);
        }
        EndScope();

        if (classStmt.Superclass is not null)
        {
            EndScope();
        }
        currentClass = enclosingClass;
    }

    private void ResolveFunction(Stmt.Function function, FunctionKind kind)
    {
        FunctionKind enclosingFunction = currentFunction;
        currentFunction = kind;
        BeginScope();
        foreach (Token parameter in function.Params)
        {
            Declare(parameter);
            Define(parameter);
        }
        Resolve(function.Body);
        EndScope();
        currentFunction = enclosingFunction;
    }

    private void Resolve(Expr expr)
    {
        switch (expr)
        {
            case Expr.Variable variable:
                if (scopes.Count > 0 && scopes[^1].TryGetValue(variable.Name.Lexeme, out bool ready) && !ready)
                {
                    reporter.Error(variable.Name, "Can't read local variable in its own initializer.");
                }
                ResolveLocal(expr, variable.Name);
                break;
            case Expr.Assign assign:
                Resolve(assign.Value);
                ResolveLocal(expr, assign.Name);
                break;
            case Expr.Binary binary:
                Resolve(binary.Left);
                Resolve(binary.Right);
                break;
            case Expr.Logical logical:
                Resolve(logical.Left);
                Resolve(logical.Right);
                break;
            case Expr.Call call:
                Resolve(call.Callee);
                foreach (Expr argument in call.Arguments)
                {
                    Resolve(argument);
                }
                break;
            case Expr.Get get:
                Resolve(get.Obj);
                break;
            case Expr.Set set:
                Resolve(set.Value);
                Resolve(set.Obj);
                break;
            case Expr.Grouping grouping:
                Resolve(grouping.Inner);
                break;
            case Expr.Unary unary:
                Resolve(unary.Right);
                break;
            case Expr.Literal _:
                break;
            case Expr.This thisExpr:
                if (currentClass == ClassKind.None)
                {
                    reporter.Error(thisExpr.Keyword, "Can't use 'this' outside of a class.");
                }
                else
                {
                    ResolveLocal(expr, thisExpr.Keyword);
                }
                break;
            case Expr.Super superExpr:
                if (currentClass == ClassKind.None)
                {
                    reporter.Error(superExpr.Keyword, "Can't use 'super' outside of a class.");
                }
                else if (currentClass != ClassKind.Subclass)
                {
                    reporter.Error(superExpr.Keyword, "Can't use 'super' in a class with no superclass.");
                }
                else
                {
                    ResolveLocal(expr, superExpr.Keyword);
                }
                break;
            default:
                throw new InvalidOperationException($"Unknown expression {expr.GetType().Name}");
        }
    }

    /// <summary>Tells the interpreter how many scopes out the name lives. Nothing found means it's a global.</summary>
    private void ResolveLocal(Expr expr, Token name)
    {
        for (int i = scopes.Count - 1; i >= 0; i--)
        {
            if (scopes[i].ContainsKey(name.Lexeme))
            {
                interpreter.Resolve(expr, scopes.Count - 1 - i);
                return;
            }
        }
    }

    private void BeginScope() => scopes.Add(new Dictionary<string, bool>());

    private void EndScope() => scopes.RemoveAt(scopes.Count - 1);

    /// <summary>Declared but not ready yet, so its own initializer can't read it.</summary>
    private void Declare(Token name)
    {
        if (scopes.Count == 0)
        {
            return;
        }
        Dictionary<string, bool> scope = scopes[^1];
        if (scope.ContainsKey(name.Lexeme))
        {
            reporter.Error(name, "Already a variable with this name in this scope.");
        }
        scope[name.Lexeme] = false;
    }

    private void Define(Token name)
    {
        if (scopes.Count > 0)
        {
            scopes[^1][name.Lexeme] = true;
        }
    }
}
