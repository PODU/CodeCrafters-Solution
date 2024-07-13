#include "interpreter.hpp"
#include <string>
#include "reporter.hpp"

namespace {

double number(const Token& op, const Value& operand, const char* message) {
    if (operand.isNumber()) return operand.asNumber();
    throw RuntimeError(op, message);
}

// Deeper than this, a call is a "Stack overflow." runtime error rather than a native stack overflow.
const int MAX_CALL_DEPTH = 10000;

// Restores the interpreter's current environment on every way out of a block, including errors and returns.
struct EnvironmentRestorer {
    std::shared_ptr<Environment>& slot;
    std::shared_ptr<Environment> previous;
    EnvironmentRestorer(std::shared_ptr<Environment>& slot, const std::shared_ptr<Environment>& next)
        : slot(slot), previous(slot) {
        slot = next;
    }
    ~EnvironmentRestorer() { slot = previous; }
};

// Counts a call as in progress for as long as it runs.
struct CallDepthGuard {
    int& depth;
    explicit CallDepthGuard(int& depth) : depth(depth) { ++depth; }
    ~CallDepthGuard() { --depth; }
};

} // namespace

Interpreter::Interpreter(std::string& out)
    : globals_(std::make_shared<Environment>()), environment_(globals_), out_(out), callDepth_(0) {
    globals_->define("clock", Value::callable(std::make_shared<NativeClock>()));
}

void Interpreter::execute(const std::vector<StmtPtr>& program) {
    for (std::size_t i = 0; i < program.size(); i++) execute(*program[i]);
}

Interpreter::Completion Interpreter::execute(const Stmt& stmt) {
    switch (stmt.kind) {
        case Stmt::EXPRESSION:
            evaluate(*static_cast<const ExpressionStmt&>(stmt).expression);
            break;
        case Stmt::PRINT:
            out_ += evaluate(*static_cast<const PrintStmt&>(stmt).expression).toString();
            out_ += '\n';
            break;
        case Stmt::VAR: {
            const VarStmt& s = static_cast<const VarStmt&>(stmt);
            Value value;
            if (s.initializer) value = evaluate(*s.initializer);
            environment_->define(s.name.lexeme, value);
            break;
        }
        case Stmt::BLOCK:
            return executeBlock(static_cast<const BlockStmt&>(stmt).statements,
                                std::make_shared<Environment>(environment_));
        case Stmt::IF: {
            const IfStmt& s = static_cast<const IfStmt&>(stmt);
            if (evaluate(*s.condition).isTruthy()) return execute(*s.thenBranch);
            if (s.elseBranch) return execute(*s.elseBranch);
            break;
        }
        case Stmt::WHILE: {
            const WhileStmt& s = static_cast<const WhileStmt&>(stmt);
            while (evaluate(*s.condition).isTruthy()) {
                if (execute(*s.body) == RETURNED) return RETURNED;
            }
            break;
        }
        case Stmt::FUNCTION: {
            // The tree outlives the run, so a non-owning alias of the node is safe.
            const FunctionStmt& s = static_cast<const FunctionStmt&>(stmt);
            std::shared_ptr<FunctionStmt> declaration(std::shared_ptr<FunctionStmt>(), const_cast<FunctionStmt*>(&s));
            environment_->define(s.name.lexeme,
                                 Value::callable(std::make_shared<LoxFunction>(declaration, environment_, false)));
            break;
        }
        case Stmt::RETURN: {
            // Hands the value back by returning RETURNED up through each enclosing statement.
            const ReturnStmt& s = static_cast<const ReturnStmt&>(stmt);
            returnValue_ = s.value ? evaluate(*s.value) : Value();
            return RETURNED;
        }
        case Stmt::CLASS:
            defineClass(static_cast<const ClassStmt&>(stmt));
            break;
    }
    return COMPLETED;
}

Interpreter::Completion Interpreter::executeBlock(const std::vector<StmtPtr>& statements,
                                                  const std::shared_ptr<Environment>& scope) {
    EnvironmentRestorer restore(environment_, scope);
    for (std::size_t i = 0; i < statements.size(); i++) {
        if (execute(*statements[i]) == RETURNED) return RETURNED;
    }
    return COMPLETED;
}

void Interpreter::defineClass(const ClassStmt& stmt) {
    std::shared_ptr<LoxClass> superclass;
    if (stmt.superclass) {
        Value value = evaluate(*stmt.superclass);
        if (value.isCallable()) superclass = std::dynamic_pointer_cast<LoxClass>(value.asCallable());
        if (!superclass) throw RuntimeError(stmt.superclass->name, "Superclass must be a class.");
    }

    environment_->define(stmt.name.lexeme, Value());
    if (superclass) {
        // Matches the extra scope the resolver made, so "super" sits where it expects.
        environment_ = std::make_shared<Environment>(environment_);
        environment_->define("super", Value::callable(superclass));
    }

    std::map<std::string, std::shared_ptr<LoxFunction> > methods;
    for (std::size_t i = 0; i < stmt.methods.size(); i++) {
        const std::shared_ptr<FunctionStmt>& method = stmt.methods[i];
        bool isInitializer = method->name.lexeme == "init";
        methods[method->name.lexeme] = std::make_shared<LoxFunction>(method, environment_, isInitializer);
    }
    std::shared_ptr<LoxClass> loxClass = std::make_shared<LoxClass>(stmt.name.lexeme, superclass, methods);

    if (superclass) environment_ = environment_->enclosing;
    environment_->assign(stmt.name, Value::callable(loxClass));
}

Value Interpreter::evaluate(const Expr& expr) {
    switch (expr.kind) {
        case Expr::LITERAL:
            return static_cast<const LiteralExpr&>(expr).value;
        case Expr::GROUPING:
            return evaluate(*static_cast<const GroupingExpr&>(expr).expression);
        case Expr::UNARY:
            return unary(static_cast<const UnaryExpr&>(expr));
        case Expr::BINARY:
            return binary(static_cast<const BinaryExpr&>(expr));
        case Expr::LOGICAL: {
            // Short-circuits, and hands back the operand itself rather than true or false.
            const LogicalExpr& e = static_cast<const LogicalExpr&>(expr);
            Value left = evaluate(*e.left);
            bool isOr = e.op.type == OR;
            if (isOr == left.isTruthy()) return left;
            return evaluate(*e.right);
        }
        case Expr::VARIABLE:
            return lookUp(static_cast<const VariableExpr&>(expr).name, expr);
        case Expr::ASSIGN: {
            const AssignExpr& e = static_cast<const AssignExpr&>(expr);
            Value value = evaluate(*e.value);
            std::unordered_map<const Expr*, int>::const_iterator depth = localDepths_.find(&expr);
            if (depth != localDepths_.end()) {
                environment_->assignAt(depth->second, e.name, value);
            } else {
                globals_->assign(e.name, value);
            }
            return value;
        }
        case Expr::CALL:
            return call(static_cast<const CallExpr&>(expr));
        case Expr::GET: {
            const GetExpr& e = static_cast<const GetExpr&>(expr);
            Value object = evaluate(*e.object);
            if (object.isInstance()) return object.asInstance()->get(e.name);
            throw RuntimeError(e.name, "Only instances have properties.");
        }
        case Expr::SET: {
            const SetExpr& e = static_cast<const SetExpr&>(expr);
            Value object = evaluate(*e.object);
            if (!object.isInstance()) throw RuntimeError(e.name, "Only instances have fields.");
            Value value = evaluate(*e.value);
            object.asInstance()->set(e.name, value);
            return value;
        }
        case Expr::THIS:
            return lookUp(static_cast<const ThisExpr&>(expr).keyword, expr);
        case Expr::SUPER:
            return superMethod(static_cast<const SuperExpr&>(expr));
    }
    return Value();
}

Value Interpreter::unary(const UnaryExpr& expr) {
    Value right = evaluate(*expr.right);
    if (expr.op.type == BANG) return Value::boolean(!right.isTruthy());
    return Value::number(-number(expr.op, right, "Operand must be a number."));
}

Value Interpreter::binary(const BinaryExpr& expr) {
    Value left = evaluate(*expr.left);
    Value right = evaluate(*expr.right);
    const Token& op = expr.op;

    switch (op.type) {
        case PLUS:
            if (left.isNumber() && right.isNumber()) return Value::number(left.asNumber() + right.asNumber());
            if (left.isString() && right.isString()) return Value::string(left.asString() + right.asString());
            throw RuntimeError(op, "Operands must be two numbers or two strings.");
        case EQUAL_EQUAL:
            return Value::boolean(left.equals(right));
        case BANG_EQUAL:
            return Value::boolean(!left.equals(right));
        default:
            break; // everything else needs two numbers, checked below
    }

    double a = number(op, left, "Operands must be numbers.");
    double b = number(op, right, "Operands must be numbers.");
    switch (op.type) {
        case MINUS: return Value::number(a - b);
        case STAR: return Value::number(a * b);
        case SLASH: return Value::number(a / b); // dividing by zero gives infinity, as with any double
        case GREATER: return Value::boolean(a > b);
        case GREATER_EQUAL: return Value::boolean(a >= b);
        case LESS: return Value::boolean(a < b);
        case LESS_EQUAL: return Value::boolean(a <= b);
        default: return Value();
    }
}

Value Interpreter::call(const CallExpr& expr) {
    Value callee = evaluate(*expr.callee);
    std::vector<Value> arguments;
    arguments.reserve(expr.arguments.size());
    for (std::size_t i = 0; i < expr.arguments.size(); i++) arguments.push_back(evaluate(*expr.arguments[i]));

    if (!callee.isCallable()) throw RuntimeError(expr.paren, "Can only call functions and classes.");
    Callable& function = *callee.asCallable();
    if (static_cast<int>(arguments.size()) != function.arity()) {
        // std::to_string rather than a stream: a stream here would swell this frame, and calls nest deeply.
        throw RuntimeError(expr.paren, "Expected " + std::to_string(function.arity()) + " arguments but got " +
                                           std::to_string(arguments.size()) + ".");
    }
    if (callDepth_ >= MAX_CALL_DEPTH) throw RuntimeError(expr.paren, "Stack overflow.");
    CallDepthGuard guard(callDepth_);
    return function.call(*this, arguments);
}

Value Interpreter::superMethod(const SuperExpr& expr) {
    int depth = localDepths_[&expr];
    std::shared_ptr<LoxClass> superclass =
        std::static_pointer_cast<LoxClass>(environment_->getAt(depth, "super").asCallable());
    // "this" always lives one scope inside the scope that holds "super".
    std::shared_ptr<LoxInstance> instance = environment_->getAt(depth - 1, "this").asInstance();
    std::shared_ptr<LoxFunction> method = superclass->findMethod(expr.method.lexeme);
    if (!method) throw RuntimeError(expr.method, "Undefined property '" + expr.method.lexeme + "'.");
    return Value::callable(method->bind(instance));
}

Value Interpreter::lookUp(const Token& name, const Expr& expr) {
    std::unordered_map<const Expr*, int>::const_iterator depth = localDepths_.find(&expr);
    if (depth != localDepths_.end()) return environment_->getAt(depth->second, name.lexeme);
    return globals_->get(name);
}
