import java.util.ArrayDeque;
import java.util.Deque;
import java.util.HashMap;
import java.util.List;
import java.util.Map;

/**
 * Runs once over the program before it executes. It works out, for every
 * variable use, how many scopes out its declaration lives, so a closure keeps
 * seeing the variable it closed over even if a same-named one appears later.
 * It also catches mistakes like returning from top-level code.
 */
final class Resolver {
    private enum FunctionKind { NONE, FUNCTION, METHOD, INITIALIZER }

    private enum ClassKind { NONE, CLASS, SUBCLASS }

    private final Interpreter interpreter;
    private final Reporter reporter;

    // Each scope maps a name to whether its initializer has finished. Globals aren't tracked.
    private final Deque<Map<String, Boolean>> scopes = new ArrayDeque<>();
    private FunctionKind currentFunction = FunctionKind.NONE;
    private ClassKind currentClass = ClassKind.NONE;

    Resolver(Interpreter interpreter, Reporter reporter) {
        this.interpreter = interpreter;
        this.reporter = reporter;
    }

    void resolve(List<Stmt> statements) {
        statements.forEach(this::resolve);
    }

    private void resolve(Stmt stmt) {
        switch (stmt) {
            case Stmt.Block block -> {
                beginScope();
                resolve(block.statements());
                endScope();
            }
            case Stmt.Var var -> {
                declare(var.name());
                if (var.initializer() != null) {
                    resolve(var.initializer());
                }
                define(var.name());
            }
            case Stmt.Function function -> {
                // Defined before the body is resolved, so a function can call itself.
                declare(function.name());
                define(function.name());
                resolveFunction(function, FunctionKind.FUNCTION);
            }
            case Stmt.Class classStmt -> resolveClass(classStmt);
            case Stmt.Expression expression -> resolve(expression.expression());
            case Stmt.If ifStmt -> {
                resolve(ifStmt.condition());
                resolve(ifStmt.thenBranch());
                if (ifStmt.elseBranch() != null) {
                    resolve(ifStmt.elseBranch());
                }
            }
            case Stmt.Print print -> resolve(print.expression());
            case Stmt.Return returnStmt -> {
                if (currentFunction == FunctionKind.NONE) {
                    reporter.error(returnStmt.keyword(), "Can't return from top-level code.");
                }
                if (returnStmt.value() != null) {
                    if (currentFunction == FunctionKind.INITIALIZER) {
                        reporter.error(returnStmt.keyword(), "Can't return a value from an initializer.");
                    }
                    resolve(returnStmt.value());
                }
            }
            case Stmt.While whileStmt -> {
                resolve(whileStmt.condition());
                resolve(whileStmt.body());
            }
        }
    }

    private void resolveClass(Stmt.Class classStmt) {
        ClassKind enclosingClass = currentClass;
        currentClass = ClassKind.CLASS;
        declare(classStmt.name());
        define(classStmt.name());

        if (classStmt.superclass() != null) {
            if (classStmt.name().lexeme().equals(classStmt.superclass().name().lexeme())) {
                reporter.error(classStmt.superclass().name(), "A class can't inherit from itself.");
            }
            currentClass = ClassKind.SUBCLASS;
            resolve(classStmt.superclass());
            // Methods of a subclass sit inside an extra scope that holds "super".
            beginScope();
            scopes.peek().put("super", true);
        }

        beginScope();
        scopes.peek().put("this", true);
        for (Stmt.Function method : classStmt.methods()) {
            FunctionKind kind = method.name().lexeme().equals("init") ? FunctionKind.INITIALIZER : FunctionKind.METHOD;
            resolveFunction(method, kind);
        }
        endScope();

        if (classStmt.superclass() != null) {
            endScope();
        }
        currentClass = enclosingClass;
    }

    private void resolveFunction(Stmt.Function function, FunctionKind kind) {
        FunctionKind enclosingFunction = currentFunction;
        currentFunction = kind;
        beginScope();
        for (Token parameter : function.params()) {
            declare(parameter);
            define(parameter);
        }
        resolve(function.body());
        endScope();
        currentFunction = enclosingFunction;
    }

    private void resolve(Expr expr) {
        switch (expr) {
            case Expr.Variable variable -> {
                if (!scopes.isEmpty() && scopes.peek().get(variable.name().lexeme()) == Boolean.FALSE) {
                    reporter.error(variable.name(), "Can't read local variable in its own initializer.");
                }
                resolveLocal(expr, variable.name());
            }
            case Expr.Assign assign -> {
                resolve(assign.value());
                resolveLocal(expr, assign.name());
            }
            case Expr.Binary binary -> {
                resolve(binary.left());
                resolve(binary.right());
            }
            case Expr.Logical logical -> {
                resolve(logical.left());
                resolve(logical.right());
            }
            case Expr.Call call -> {
                resolve(call.callee());
                call.arguments().forEach(this::resolve);
            }
            case Expr.Get get -> resolve(get.object());
            case Expr.Set set -> {
                resolve(set.value());
                resolve(set.object());
            }
            case Expr.Grouping grouping -> resolve(grouping.expression());
            case Expr.Unary unary -> resolve(unary.right());
            case Expr.Literal ignored -> { }
            case Expr.This thisExpr -> {
                if (currentClass == ClassKind.NONE) {
                    reporter.error(thisExpr.keyword(), "Can't use 'this' outside of a class.");
                } else {
                    resolveLocal(expr, thisExpr.keyword());
                }
            }
            case Expr.Super superExpr -> {
                if (currentClass == ClassKind.NONE) {
                    reporter.error(superExpr.keyword(), "Can't use 'super' outside of a class.");
                } else if (currentClass != ClassKind.SUBCLASS) {
                    reporter.error(superExpr.keyword(), "Can't use 'super' in a class with no superclass.");
                } else {
                    resolveLocal(expr, superExpr.keyword());
                }
            }
        }
    }

    /** Tells the interpreter how many scopes out the name lives. Nothing found means it's a global. */
    private void resolveLocal(Expr expr, Token name) {
        int depth = 0;
        for (Map<String, Boolean> scope : scopes) {
            if (scope.containsKey(name.lexeme())) {
                interpreter.resolve(expr, depth);
                return;
            }
            depth++;
        }
    }

    private void beginScope() {
        scopes.push(new HashMap<>());
    }

    private void endScope() {
        scopes.pop();
    }

    /** Declared but not ready yet, so its own initializer can't read it. */
    private void declare(Token name) {
        if (scopes.isEmpty()) {
            return;
        }
        Map<String, Boolean> scope = scopes.peek();
        if (scope.containsKey(name.lexeme())) {
            reporter.error(name, "Already a variable with this name in this scope.");
        }
        scope.put(name.lexeme(), false);
    }

    private void define(Token name) {
        if (!scopes.isEmpty()) {
            scopes.peek().put(name.lexeme(), true);
        }
    }
}
