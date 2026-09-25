/**
 * Runs once over the program before it executes. It works out, for every
 * variable use, how many scopes out its declaration lives, so a closure keeps
 * seeing the variable it closed over even if a same-named one appears later.
 * It also catches mistakes like returning from top-level code.
 */
class Resolver(private val interpreter: Interpreter, private val reporter: Reporter) {
    private enum class FunctionKind { NONE, FUNCTION, METHOD, INITIALIZER }

    private enum class ClassKind { NONE, CLASS, SUBCLASS }

    // Each scope maps a name to whether its initializer has finished. Globals aren't tracked.
    // The innermost scope is the last element.
    private val scopes = ArrayList<HashMap<String, Boolean>>()
    private var currentFunction = FunctionKind.NONE
    private var currentClass = ClassKind.NONE

    fun resolve(statements: List<Stmt>) {
        for (statement in statements) resolve(statement)
    }

    private fun resolve(stmt: Stmt) {
        when (stmt) {
            is Stmt.Block -> {
                beginScope()
                resolve(stmt.statements)
                endScope()
            }
            is Stmt.Var -> {
                declare(stmt.name)
                stmt.initializer?.let { resolve(it) }
                define(stmt.name)
            }
            is Stmt.Function -> {
                // Defined before the body is resolved, so a function can call itself.
                declare(stmt.name)
                define(stmt.name)
                resolveFunction(stmt, FunctionKind.FUNCTION)
            }
            is Stmt.Class -> resolveClass(stmt)
            is Stmt.Expression -> resolve(stmt.expression)
            is Stmt.If -> {
                resolve(stmt.condition)
                resolve(stmt.thenBranch)
                stmt.elseBranch?.let { resolve(it) }
            }
            is Stmt.Print -> resolve(stmt.expression)
            is Stmt.Return -> {
                if (currentFunction == FunctionKind.NONE) {
                    reporter.error(stmt.keyword, "Can't return from top-level code.")
                }
                stmt.value?.let {
                    if (currentFunction == FunctionKind.INITIALIZER) {
                        reporter.error(stmt.keyword, "Can't return a value from an initializer.")
                    }
                    resolve(it)
                }
            }
            is Stmt.While -> {
                resolve(stmt.condition)
                resolve(stmt.body)
            }
        }
    }

    private fun resolveClass(classStmt: Stmt.Class) {
        val enclosingClass = currentClass
        currentClass = ClassKind.CLASS
        declare(classStmt.name)
        define(classStmt.name)

        val superclass = classStmt.superclass
        if (superclass != null) {
            if (classStmt.name.lexeme == superclass.name.lexeme) {
                reporter.error(superclass.name, "A class can't inherit from itself.")
            }
            currentClass = ClassKind.SUBCLASS
            resolve(superclass)
            // Methods of a subclass sit inside an extra scope that holds "super".
            beginScope()
            scopes.last()["super"] = true
        }

        beginScope()
        scopes.last()["this"] = true
        for (method in classStmt.methods) {
            val kind = if (method.name.lexeme == "init") FunctionKind.INITIALIZER else FunctionKind.METHOD
            resolveFunction(method, kind)
        }
        endScope()

        if (superclass != null) endScope()
        currentClass = enclosingClass
    }

    private fun resolveFunction(function: Stmt.Function, kind: FunctionKind) {
        val enclosingFunction = currentFunction
        currentFunction = kind
        beginScope()
        for (parameter in function.params) {
            declare(parameter)
            define(parameter)
        }
        resolve(function.body)
        endScope()
        currentFunction = enclosingFunction
    }

    private fun resolve(expr: Expr) {
        when (expr) {
            is Expr.Variable -> {
                if (scopes.isNotEmpty() && scopes.last()[expr.name.lexeme] == false) {
                    reporter.error(expr.name, "Can't read local variable in its own initializer.")
                }
                resolveLocal(expr, expr.name)
            }
            is Expr.Assign -> {
                resolve(expr.value)
                resolveLocal(expr, expr.name)
            }
            is Expr.Binary -> {
                resolve(expr.left)
                resolve(expr.right)
            }
            is Expr.Logical -> {
                resolve(expr.left)
                resolve(expr.right)
            }
            is Expr.Call -> {
                resolve(expr.callee)
                for (argument in expr.arguments) resolve(argument)
            }
            is Expr.Get -> resolve(expr.obj)
            is Expr.Set -> {
                resolve(expr.value)
                resolve(expr.obj)
            }
            is Expr.Grouping -> resolve(expr.expression)
            is Expr.Unary -> resolve(expr.right)
            is Expr.Literal -> {}
            is Expr.This -> {
                if (currentClass == ClassKind.NONE) {
                    reporter.error(expr.keyword, "Can't use 'this' outside of a class.")
                } else {
                    resolveLocal(expr, expr.keyword)
                }
            }
            is Expr.Super -> when {
                currentClass == ClassKind.NONE ->
                    reporter.error(expr.keyword, "Can't use 'super' outside of a class.")
                currentClass != ClassKind.SUBCLASS ->
                    reporter.error(expr.keyword, "Can't use 'super' in a class with no superclass.")
                else -> resolveLocal(expr, expr.keyword)
            }
        }
    }

    /** Tells the interpreter how many scopes out the name lives. Nothing found means it's a global. */
    private fun resolveLocal(expr: Expr, name: Token) {
        for (i in scopes.indices.reversed()) {
            if (scopes[i].containsKey(name.lexeme)) {
                interpreter.resolve(expr, scopes.size - 1 - i)
                return
            }
        }
    }

    private fun beginScope() {
        scopes.add(HashMap())
    }

    private fun endScope() {
        scopes.removeAt(scopes.size - 1)
    }

    /** Declared but not ready yet, so its own initializer can't read it. */
    private fun declare(name: Token) {
        if (scopes.isEmpty()) return
        val scope = scopes.last()
        if (scope.containsKey(name.lexeme)) {
            reporter.error(name, "Already a variable with this name in this scope.")
        }
        scope[name.lexeme] = false
    }

    private fun define(name: Token) {
        if (scopes.isNotEmpty()) scopes.last()[name.lexeme] = true
    }
}
