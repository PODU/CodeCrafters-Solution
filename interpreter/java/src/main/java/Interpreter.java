import java.io.PrintStream;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.IdentityHashMap;
import java.util.List;
import java.util.Map;

/** Walks the syntax tree and runs it. */
final class Interpreter {
    final Environment globals = new Environment();
    private Environment environment = globals;
    private final PrintStream out;

    // Keyed by node identity, not equality: two identical "a" expressions on the
    // same line are equal records, but they can live in different scopes.
    private final Map<Expr, Integer> locals = new IdentityHashMap<>();

    Interpreter(PrintStream out) {
        this.out = out;
        globals.define("clock", new LoxCallable() {
            @Override
            public int arity() {
                return 0;
            }

            @Override
            public Object call(Interpreter interpreter, List<Object> arguments) {
                return System.currentTimeMillis() / 1000.0;
            }

            @Override
            public String toString() {
                return "<native fn>";
            }
        });
    }

    void execute(List<Stmt> program) {
        program.forEach(this::execute);
    }

    /** Called by the resolver for every variable that isn't a global. */
    void resolve(Expr expr, int depth) {
        locals.put(expr, depth);
    }

    private void execute(Stmt stmt) {
        switch (stmt) {
            case Stmt.Expression expression -> evaluate(expression.expression());
            case Stmt.Print print -> out.println(stringify(evaluate(print.expression())));
            case Stmt.Var var -> environment.define(var.name().lexeme(),
                    var.initializer() == null ? null : evaluate(var.initializer()));
            case Stmt.Block block -> executeBlock(block.statements(), new Environment(environment));
            case Stmt.If ifStmt -> {
                if (isTruthy(evaluate(ifStmt.condition()))) {
                    execute(ifStmt.thenBranch());
                } else if (ifStmt.elseBranch() != null) {
                    execute(ifStmt.elseBranch());
                }
            }
            case Stmt.While whileStmt -> {
                while (isTruthy(evaluate(whileStmt.condition()))) {
                    execute(whileStmt.body());
                }
            }
            case Stmt.Function function ->
                    environment.define(function.name().lexeme(), new LoxFunction(function, environment, false));
            case Stmt.Return returnStmt ->
                    throw new LoxFunction.Return(returnStmt.value() == null ? null : evaluate(returnStmt.value()));
            case Stmt.Class classStmt -> defineClass(classStmt);
        }
    }

    void executeBlock(List<Stmt> statements, Environment scope) {
        Environment previous = environment;
        try {
            environment = scope;
            statements.forEach(this::execute);
        } finally {
            environment = previous; // also on errors and returns, which unwind through here
        }
    }

    private void defineClass(Stmt.Class classStmt) {
        LoxClass superclass = null;
        if (classStmt.superclass() != null) {
            Object value = evaluate(classStmt.superclass());
            if (!(value instanceof LoxClass loxClass)) {
                throw new RuntimeError(classStmt.superclass().name(), "Superclass must be a class.");
            }
            superclass = loxClass;
        }

        environment.define(classStmt.name().lexeme(), null);
        if (superclass != null) {
            // Matches the extra scope the resolver made, so "super" sits where it expects.
            environment = new Environment(environment);
            environment.define("super", superclass);
        }

        Map<String, LoxFunction> methods = new HashMap<>();
        for (Stmt.Function method : classStmt.methods()) {
            methods.put(method.name().lexeme(),
                    new LoxFunction(method, environment, method.name().lexeme().equals("init")));
        }
        LoxClass loxClass = new LoxClass(classStmt.name().lexeme(), superclass, methods);

        if (superclass != null) {
            environment = environment.enclosing;
        }
        environment.assign(classStmt.name(), loxClass);
    }

    Object evaluate(Expr expr) {
        return switch (expr) {
            case Expr.Literal literal -> literal.value();
            case Expr.Grouping grouping -> evaluate(grouping.expression());
            case Expr.Unary unary -> unary(unary);
            case Expr.Binary binary -> binary(binary);
            case Expr.Logical logical -> {
                // Short-circuits, and hands back the operand itself rather than true or false.
                Object left = evaluate(logical.left());
                boolean isOr = logical.operator().type() == TokenType.OR;
                if (isOr == isTruthy(left)) {
                    yield left;
                }
                yield evaluate(logical.right());
            }
            case Expr.Variable variable -> lookUp(variable.name(), expr);
            case Expr.Assign assign -> {
                Object value = evaluate(assign.value());
                Integer depth = locals.get(expr);
                if (depth != null) {
                    environment.assignAt(depth, assign.name(), value);
                } else {
                    globals.assign(assign.name(), value);
                }
                yield value;
            }
            case Expr.Call call -> call(call);
            case Expr.Get get -> {
                Object object = evaluate(get.object());
                if (object instanceof LoxInstance instance) {
                    yield instance.get(get.name());
                }
                throw new RuntimeError(get.name(), "Only instances have properties.");
            }
            case Expr.Set set -> {
                Object object = evaluate(set.object());
                if (!(object instanceof LoxInstance instance)) {
                    throw new RuntimeError(set.name(), "Only instances have fields.");
                }
                Object value = evaluate(set.value());
                instance.set(set.name(), value);
                yield value;
            }
            case Expr.This thisExpr -> lookUp(thisExpr.keyword(), expr);
            case Expr.Super superExpr -> superMethod(superExpr);
        };
    }

    private Object unary(Expr.Unary unary) {
        Object right = evaluate(unary.right());
        if (unary.operator().type() == TokenType.BANG) {
            return !isTruthy(right);
        }
        return -number(unary.operator(), right, "Operand must be a number.");
    }

    private Object binary(Expr.Binary binary) {
        Object left = evaluate(binary.left());
        Object right = evaluate(binary.right());
        Token operator = binary.operator();

        switch (operator.type()) {
            case PLUS -> {
                if (left instanceof Double a && right instanceof Double b) {
                    return a + b;
                }
                if (left instanceof String a && right instanceof String b) {
                    return a + b;
                }
                throw new RuntimeError(operator, "Operands must be two numbers or two strings.");
            }
            case EQUAL_EQUAL -> {
                return isEqual(left, right);
            }
            case BANG_EQUAL -> {
                return !isEqual(left, right);
            }
            default -> { } // everything else needs two numbers, checked below
        }

        double a = number(operator, left, "Operands must be numbers.");
        double b = number(operator, right, "Operands must be numbers.");
        return switch (operator.type()) {
            case MINUS -> a - b;
            case STAR -> a * b;
            case SLASH -> a / b; // dividing by zero gives infinity, as with any double
            case GREATER -> a > b;
            case GREATER_EQUAL -> a >= b;
            case LESS -> a < b;
            case LESS_EQUAL -> a <= b;
            default -> throw new IllegalStateException("unexpected binary operator " + operator.lexeme());
        };
    }

    private Object call(Expr.Call call) {
        Object callee = evaluate(call.callee());
        List<Object> arguments = new ArrayList<>();
        for (Expr argument : call.arguments()) {
            arguments.add(evaluate(argument));
        }

        if (!(callee instanceof LoxCallable function)) {
            throw new RuntimeError(call.paren(), "Can only call functions and classes.");
        }
        if (arguments.size() != function.arity()) {
            throw new RuntimeError(call.paren(),
                    "Expected " + function.arity() + " arguments but got " + arguments.size() + ".");
        }
        return function.call(this, arguments);
    }

    private Object superMethod(Expr.Super superExpr) {
        int depth = locals.get(superExpr);
        LoxClass superclass = (LoxClass) environment.getAt(depth, "super");
        // "this" always lives one scope inside the scope that holds "super".
        LoxInstance instance = (LoxInstance) environment.getAt(depth - 1, "this");
        LoxFunction method = superclass.findMethod(superExpr.method().lexeme());
        if (method == null) {
            throw new RuntimeError(superExpr.method(), "Undefined property '" + superExpr.method().lexeme() + "'.");
        }
        return method.bind(instance);
    }

    private Object lookUp(Token name, Expr expr) {
        Integer depth = locals.get(expr);
        return depth != null ? environment.getAt(depth, name.lexeme()) : globals.get(name);
    }

    /** Only false and nil are falsey. Everything else, including 0 and "", is true. */
    private static boolean isTruthy(Object value) {
        if (value == null) {
            return false;
        }
        return !(value instanceof Boolean bool) || bool;
    }

    private static boolean isEqual(Object a, Object b) {
        if (a == null) {
            return b == null;
        }
        // Compare numbers as doubles, not with Double.equals, so -0 == 0 and NaN != NaN as IEEE 754 says.
        if (a instanceof Double x && b instanceof Double y) {
            return x.doubleValue() == y.doubleValue();
        }
        return a.equals(b);
    }

    private static double number(Token operator, Object operand, String message) {
        if (operand instanceof Double value) {
            return value;
        }
        throw new RuntimeError(operator, message);
    }

    static String stringify(Object value) {
        if (value == null) {
            return "nil";
        }
        if (value instanceof Double number) {
            return Numbers.plain(number);
        }
        return value.toString();
    }
}
