import java.util.List;

sealed interface Stmt {
    record Block(List<Stmt> statements) implements Stmt { }

    /** superclass is null when the class doesn't extend anything. */
    record Class(Token name, Expr.Variable superclass, List<Function> methods) implements Stmt { }

    record Expression(Expr expression) implements Stmt { }

    record Function(Token name, List<Token> params, List<Stmt> body) implements Stmt { }

    /** elseBranch is null when there's no else. */
    record If(Expr condition, Stmt thenBranch, Stmt elseBranch) implements Stmt { }

    record Print(Expr expression) implements Stmt { }

    /** value is null for a bare return. */
    record Return(Token keyword, Expr value) implements Stmt { }

    /** initializer is null for var x; */
    record Var(Token name, Expr initializer) implements Stmt { }

    record While(Expr condition, Stmt body) implements Stmt { }
}
