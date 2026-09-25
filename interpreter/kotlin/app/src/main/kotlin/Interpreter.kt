import java.io.PrintStream
import java.util.IdentityHashMap

/** Walks the syntax tree and runs it. */
class Interpreter(private val out: PrintStream) {
    val globals = Environment()
    private var environment = globals

    // Keyed by node identity: two textually identical "a" expressions can live in different scopes.
    private val localDepths = IdentityHashMap<Expr, Int>()

    init {
        globals.define("clock", NativeFunction(0) { System.currentTimeMillis() / 1000.0 })
    }

    fun execute(program: List<Stmt>) {
        for (stmt in program) execute(stmt)
    }

    /** Called by the resolver for every variable that isn't a global. */
    fun resolve(expr: Expr, depth: Int) {
        localDepths[expr] = depth
    }

    private fun execute(stmt: Stmt) {
        when (stmt) {
            is Stmt.Expression -> evaluate(stmt.expression)
            is Stmt.Print -> {
                out.print(stringify(evaluate(stmt.expression)))
                out.print('\n')
            }
            is Stmt.Var -> environment.define(stmt.name.lexeme, stmt.initializer?.let { evaluate(it) })
            is Stmt.Block -> executeBlock(stmt.statements, Environment(environment))
            is Stmt.If -> {
                if (isTruthy(evaluate(stmt.condition))) {
                    execute(stmt.thenBranch)
                } else {
                    stmt.elseBranch?.let { execute(it) }
                }
            }
            is Stmt.While -> {
                while (isTruthy(evaluate(stmt.condition))) execute(stmt.body)
            }
            is Stmt.Function -> environment.define(stmt.name.lexeme, LoxFunction(stmt, environment, false))
            is Stmt.Return -> throw ReturnSignal(stmt.value?.let { evaluate(it) })
            is Stmt.Class -> defineClass(stmt)
        }
    }

    fun executeBlock(statements: List<Stmt>, scope: Environment) {
        val previous = environment
        try {
            environment = scope
            for (stmt in statements) execute(stmt)
        } finally {
            environment = previous // also on errors and returns, which unwind through here
        }
    }

    private fun defineClass(classStmt: Stmt.Class) {
        val superExpr = classStmt.superclass
        val superclass: LoxClass? = if (superExpr == null) null else {
            evaluate(superExpr) as? LoxClass ?: throw RuntimeError(superExpr.name, "Superclass must be a class.")
        }

        environment.define(classStmt.name.lexeme, null)
        if (superclass != null) {
            // Matches the extra scope the resolver made, so "super" sits where it expects.
            environment = Environment(environment)
            environment.define("super", superclass)
        }

        val methods = HashMap<String, LoxFunction>()
        for (method in classStmt.methods) {
            methods[method.name.lexeme] = LoxFunction(method, environment, method.name.lexeme == "init")
        }
        val loxClass = LoxClass(classStmt.name.lexeme, superclass, methods)

        if (superclass != null) environment = environment.enclosing!!
        environment.assign(classStmt.name, loxClass)
    }

    fun evaluate(expr: Expr): Any? = when (expr) {
        is Expr.Literal -> expr.value
        is Expr.Grouping -> evaluate(expr.expression)
        is Expr.Unary -> unary(expr)
        is Expr.Binary -> binary(expr)
        is Expr.Logical -> {
            // Short-circuits, and hands back the operand itself rather than true or false.
            val left = evaluate(expr.left)
            val isOr = expr.operator.type == TokenType.OR
            if (isOr == isTruthy(left)) left else evaluate(expr.right)
        }
        is Expr.Variable -> lookUp(expr.name, expr)
        is Expr.Assign -> {
            val value = evaluate(expr.value)
            val depth = localDepths[expr]
            if (depth != null) environment.assignAt(depth, expr.name, value) else globals.assign(expr.name, value)
            value
        }
        is Expr.Call -> call(expr)
        is Expr.Get -> {
            val obj = evaluate(expr.obj)
            if (obj is LoxInstance) obj.get(expr.name)
            else throw RuntimeError(expr.name, "Only instances have properties.")
        }
        is Expr.Set -> {
            val obj = evaluate(expr.obj) as? LoxInstance
                ?: throw RuntimeError(expr.name, "Only instances have fields.")
            val value = evaluate(expr.value)
            obj.set(expr.name, value)
            value
        }
        is Expr.This -> lookUp(expr.keyword, expr)
        is Expr.Super -> superMethod(expr)
    }

    private fun unary(unary: Expr.Unary): Any? {
        val right = evaluate(unary.right)
        if (unary.operator.type == TokenType.BANG) return !isTruthy(right)
        return -number(unary.operator, right, "Operand must be a number.")
    }

    private fun binary(binary: Expr.Binary): Any? {
        val left = evaluate(binary.left)
        val right = evaluate(binary.right)
        val operator = binary.operator

        when (operator.type) {
            TokenType.PLUS -> {
                if (left is Double && right is Double) return left + right
                if (left is String && right is String) return left + right
                throw RuntimeError(operator, "Operands must be two numbers or two strings.")
            }
            TokenType.EQUAL_EQUAL -> return isEqual(left, right)
            TokenType.BANG_EQUAL -> return !isEqual(left, right)
            else -> {} // everything else needs two numbers, checked below
        }

        val a = number(operator, left, "Operands must be numbers.")
        val b = number(operator, right, "Operands must be numbers.")
        return when (operator.type) {
            TokenType.MINUS -> a - b
            TokenType.STAR -> a * b
            TokenType.SLASH -> a / b // dividing by zero gives infinity, as with any double
            TokenType.GREATER -> a > b
            TokenType.GREATER_EQUAL -> a >= b
            TokenType.LESS -> a < b
            TokenType.LESS_EQUAL -> a <= b
            else -> throw IllegalStateException("unexpected binary operator ${operator.lexeme}")
        }
    }

    private fun call(call: Expr.Call): Any? {
        val callee = evaluate(call.callee)
        val arguments = call.arguments.map { evaluate(it) }

        val function = callee as? LoxCallable
            ?: throw RuntimeError(call.paren, "Can only call functions and classes.")
        if (arguments.size != function.arity()) {
            throw RuntimeError(call.paren, "Expected ${function.arity()} arguments but got ${arguments.size}.")
        }
        return function.call(this, arguments)
    }

    private fun superMethod(superExpr: Expr.Super): Any? {
        val depth = localDepths[superExpr]!!
        val superclass = environment.getAt(depth, "super") as LoxClass
        // "this" always lives one scope inside the scope that holds "super".
        val instance = environment.getAt(depth - 1, "this") as LoxInstance
        val method = superclass.findMethod(superExpr.method.lexeme)
            ?: throw RuntimeError(superExpr.method, "Undefined property '${superExpr.method.lexeme}'.")
        return method.bind(instance)
    }

    private fun lookUp(name: Token, expr: Expr): Any? {
        val depth = localDepths[expr]
        return if (depth != null) environment.getAt(depth, name.lexeme) else globals.get(name)
    }

    companion object {
        /** Only false and nil are falsey. Everything else, including 0 and "", is true. */
        fun isTruthy(value: Any?): Boolean = when (value) {
            null -> false
            is Boolean -> value
            else -> true
        }

        private fun isEqual(a: Any?, b: Any?): Boolean = when {
            a == null -> b == null
            // Compare as primitive doubles, so -0 == 0 and NaN != NaN as IEEE 754 says.
            a is Double && b is Double -> a.toDouble() == b.toDouble()
            else -> a == b
        }

        private fun number(operator: Token, operand: Any?, message: String): Double =
            operand as? Double ?: throw RuntimeError(operator, message)

        fun stringify(value: Any?): String = when (value) {
            null -> "nil"
            is Double -> Numbers.plain(value)
            else -> value.toString()
        }
    }
}
