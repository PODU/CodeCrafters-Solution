using System.Text;

namespace Lox;

/// <summary>Prints an expression in Lisp style, like (* (- 1.0) (group 2.0)), for the parse command.</summary>
static class AstPrinter
{
    public static string Print(Expr expr) => expr switch
    {
        Expr.Binary binary => Wrap(binary.Operator.Lexeme, binary.Left, binary.Right),
        Expr.Logical logical => Wrap(logical.Operator.Lexeme, logical.Left, logical.Right),
        Expr.Grouping grouping => Wrap("group", grouping.Inner),
        Expr.Unary unary => Wrap(unary.Operator.Lexeme, unary.Right),
        Expr.Literal literal => FormatLiteral(literal.Value),
        Expr.Variable variable => variable.Name.Lexeme,
        Expr.Assign assign => Wrap("= " + assign.Name.Lexeme, assign.Value),
        Expr.Call call => Wrap("call", call.Arguments.Prepend(call.Callee).ToArray()),
        Expr.Get get => $"(. {Print(get.Obj)} {get.Name.Lexeme})",
        Expr.Set set => $"(= {Print(set.Obj)} {set.Name.Lexeme} {Print(set.Value)})",
        Expr.This => "this",
        Expr.Super superExpr => $"(super {superExpr.Method.Lexeme})",
        _ => throw new InvalidOperationException($"Unknown expression {expr.GetType().Name}"),
    };

    private static string FormatLiteral(object? value) => value switch
    {
        null => "nil",
        double number => Numbers.Literal(number),
        bool flag => flag ? "true" : "false",
        string text => text,
        _ => value.ToString() ?? "",
    };

    private static string Wrap(string name, params Expr[] parts)
    {
        var text = new StringBuilder("(").Append(name);
        foreach (Expr part in parts)
        {
            text.Append(' ').Append(Print(part));
        }
        return text.Append(')').ToString();
    }
}
