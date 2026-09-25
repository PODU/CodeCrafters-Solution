/**
 * Syntax tree nodes. These are plain classes (not data classes), so two nodes
 * with the same contents are still distinct; the interpreter also keys its
 * resolver map with an IdentityHashMap to make that explicit.
 */
sealed class Expr {
    class Assign(val name: Token, val value: Expr) : Expr()
    class Binary(val left: Expr, val operator: Token, val right: Expr) : Expr()
    class Call(val callee: Expr, val paren: Token, val arguments: List<Expr>) : Expr()
    class Get(val obj: Expr, val name: Token) : Expr()
    class Grouping(val expression: Expr) : Expr()
    class Literal(val value: Any?) : Expr()
    class Logical(val left: Expr, val operator: Token, val right: Expr) : Expr()
    class Set(val obj: Expr, val name: Token, val value: Expr) : Expr()
    class Super(val keyword: Token, val method: Token) : Expr()
    class This(val keyword: Token) : Expr()
    class Unary(val operator: Token, val right: Expr) : Expr()
    class Variable(val name: Token) : Expr()
}

sealed class Stmt {
    class Block(val statements: List<Stmt>) : Stmt()
    class Class(val name: Token, val superclass: Expr.Variable?, val methods: List<Function>) : Stmt()
    class Expression(val expression: Expr) : Stmt()
    class Function(val name: Token, val params: List<Token>, val body: List<Stmt>) : Stmt()
    class If(val condition: Expr, val thenBranch: Stmt, val elseBranch: Stmt?) : Stmt()
    class Print(val expression: Expr) : Stmt()
    class Return(val keyword: Token, val value: Expr?) : Stmt()
    class Var(val name: Token, val initializer: Expr?) : Stmt()
    class While(val condition: Expr, val body: Stmt) : Stmt()
}
