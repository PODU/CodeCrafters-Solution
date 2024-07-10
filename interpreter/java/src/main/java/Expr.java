import java.util.List;

/**
 * Expression nodes. They're records, so careful: two nodes with the same
 * contents are equal(), which is why the resolver keys its map by identity.
 */
sealed interface Expr {
    record Assign(Token name, Expr value) implements Expr { }

    record Binary(Expr left, Token operator, Expr right) implements Expr { }

    record Call(Expr callee, Token paren, List<Expr> arguments) implements Expr { }

    record Get(Expr object, Token name) implements Expr { }

    record Grouping(Expr expression) implements Expr { }

    record Literal(Object value) implements Expr { }

    record Logical(Expr left, Token operator, Expr right) implements Expr { }

    record Set(Expr object, Token name, Expr value) implements Expr { }

    record Super(Token keyword, Token method) implements Expr { }

    record This(Token keyword) implements Expr { }

    record Unary(Token operator, Expr right) implements Expr { }

    record Variable(Token name) implements Expr { }
}
