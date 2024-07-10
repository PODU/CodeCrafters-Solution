/** Prints an expression in Lisp style, like (* (- 1.0) (group 2.0)), for the parse command. */
final class AstPrinter {
    private AstPrinter() { }

    static String print(Expr expr) {
        return switch (expr) {
            case Expr.Binary binary -> wrap(binary.operator().lexeme(), binary.left(), binary.right());
            case Expr.Logical logical -> wrap(logical.operator().lexeme(), logical.left(), logical.right());
            case Expr.Grouping grouping -> wrap("group", grouping.expression());
            case Expr.Unary unary -> wrap(unary.operator().lexeme(), unary.right());
            case Expr.Literal literal -> literal.value() instanceof Double number
                    ? Numbers.literal(number)
                    : String.valueOf(literal.value() == null ? "nil" : literal.value());
            case Expr.Variable variable -> variable.name().lexeme();
            case Expr.Assign assign -> wrap("= " + assign.name().lexeme(), assign.value());
            case Expr.Call call -> "(call " + print(call.callee()) + call.arguments().stream()
                    .map(argument -> " " + print(argument)).reduce("", String::concat) + ")";
            case Expr.Get get -> "(. " + print(get.object()) + " " + get.name().lexeme() + ")";
            case Expr.Set set -> "(= " + print(set.object()) + " " + set.name().lexeme() + " " + print(set.value()) + ")";
            case Expr.This ignored -> "this";
            case Expr.Super superExpr -> "(super " + superExpr.method().lexeme() + ")";
        };
    }

    private static String wrap(String name, Expr... parts) {
        StringBuilder text = new StringBuilder("(").append(name);
        for (Expr part : parts) {
            text.append(' ').append(print(part));
        }
        return text.append(')').toString();
    }
}
