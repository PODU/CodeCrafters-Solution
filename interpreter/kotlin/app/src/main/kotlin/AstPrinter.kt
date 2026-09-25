/** Prints an expression in Lisp style, like (* (- 1.0) (group 2.0)), for the parse command. */
object AstPrinter {
    fun print(expr: Expr): String = when (expr) {
        is Expr.Binary -> wrap(expr.operator.lexeme, expr.left, expr.right)
        is Expr.Logical -> wrap(expr.operator.lexeme, expr.left, expr.right)
        is Expr.Grouping -> wrap("group", expr.expression)
        is Expr.Unary -> wrap(expr.operator.lexeme, expr.right)
        is Expr.Literal -> when (val value = expr.value) {
            is Double -> Numbers.literal(value)
            null -> "nil"
            else -> value.toString()
        }
        is Expr.Variable -> expr.name.lexeme
        is Expr.Assign -> wrap("= " + expr.name.lexeme, expr.value)
        is Expr.Call -> "(call " + print(expr.callee) + expr.arguments.joinToString("") { " " + print(it) } + ")"
        is Expr.Get -> "(. ${print(expr.obj)} ${expr.name.lexeme})"
        is Expr.Set -> "(= ${print(expr.obj)} ${expr.name.lexeme} ${print(expr.value)})"
        is Expr.This -> "this"
        is Expr.Super -> "(super ${expr.method.lexeme})"
    }

    private fun wrap(name: String, vararg parts: Expr): String =
        "(" + name + parts.joinToString("") { " " + print(it) } + ")"
}
