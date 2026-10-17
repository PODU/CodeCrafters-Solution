namespace Lox;

/// <summary>
/// Expression nodes. They're records, so careful: two nodes with the same
/// contents are Equals(), which is why the interpreter keys its depth map by reference.
/// </summary>
abstract record Expr
{
    public sealed record Assign(Token Name, Expr Value) : Expr;

    public sealed record Binary(Expr Left, Token Operator, Expr Right) : Expr;

    public sealed record Call(Expr Callee, Token Paren, List<Expr> Arguments) : Expr;

    public sealed record Get(Expr Obj, Token Name) : Expr;

    public sealed record Grouping(Expr Inner) : Expr;

    /// <summary>Value is null (nil), a bool, a double or a string.</summary>
    public sealed record Literal(object? Value) : Expr;

    public sealed record Logical(Expr Left, Token Operator, Expr Right) : Expr;

    public sealed record Set(Expr Obj, Token Name, Expr Value) : Expr;

    public sealed record Super(Token Keyword, Token Method) : Expr;

    public sealed record This(Token Keyword) : Expr;

    public sealed record Unary(Token Operator, Expr Right) : Expr;

    public sealed record Variable(Token Name) : Expr;
}

abstract record Stmt
{
    public sealed record Block(List<Stmt> Statements) : Stmt;

    public sealed record Class(Token Name, Expr.Variable? Superclass, List<Function> Methods) : Stmt;

    public sealed record Expression(Expr Value) : Stmt;

    public sealed record Function(Token Name, List<Token> Params, List<Stmt> Body) : Stmt;

    public sealed record If(Expr Condition, Stmt ThenBranch, Stmt? ElseBranch) : Stmt;

    public sealed record Print(Expr Value) : Stmt;

    public sealed record Return(Token Keyword, Expr? Value) : Stmt;

    /// <summary>Initializer is null for var x;</summary>
    public sealed record Var(Token Name, Expr? Initializer) : Stmt;

    public sealed record While(Expr Condition, Stmt Body) : Stmt;
}
