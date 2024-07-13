#include "resolver.hpp"

void Resolver::resolve(const std::vector<StmtPtr>& statements) {
    for (std::size_t i = 0; i < statements.size(); i++) resolve(*statements[i]);
}

void Resolver::resolve(const Stmt& stmt) {
    switch (stmt.kind) {
        case Stmt::BLOCK:
            beginScope();
            resolve(static_cast<const BlockStmt&>(stmt).statements);
            endScope();
            break;
        case Stmt::VAR: {
            const VarStmt& s = static_cast<const VarStmt&>(stmt);
            declare(s.name);
            if (s.initializer) resolve(*s.initializer);
            define(s.name);
            break;
        }
        case Stmt::FUNCTION: {
            // Defined before the body is resolved, so a function can call itself.
            const FunctionStmt& s = static_cast<const FunctionStmt&>(stmt);
            declare(s.name);
            define(s.name);
            resolveFunction(s, FN_FUNCTION);
            break;
        }
        case Stmt::CLASS:
            resolveClass(static_cast<const ClassStmt&>(stmt));
            break;
        case Stmt::EXPRESSION:
            resolve(*static_cast<const ExpressionStmt&>(stmt).expression);
            break;
        case Stmt::IF: {
            const IfStmt& s = static_cast<const IfStmt&>(stmt);
            resolve(*s.condition);
            resolve(*s.thenBranch);
            if (s.elseBranch) resolve(*s.elseBranch);
            break;
        }
        case Stmt::PRINT:
            resolve(*static_cast<const PrintStmt&>(stmt).expression);
            break;
        case Stmt::RETURN: {
            const ReturnStmt& s = static_cast<const ReturnStmt&>(stmt);
            if (currentFunction_ == FN_NONE) reporter_.error(s.keyword, "Can't return from top-level code.");
            if (s.value) {
                if (currentFunction_ == FN_INITIALIZER) {
                    reporter_.error(s.keyword, "Can't return a value from an initializer.");
                }
                resolve(*s.value);
            }
            break;
        }
        case Stmt::WHILE: {
            const WhileStmt& s = static_cast<const WhileStmt&>(stmt);
            resolve(*s.condition);
            resolve(*s.body);
            break;
        }
    }
}

void Resolver::resolveClass(const ClassStmt& stmt) {
    ClassKind enclosingClass = currentClass_;
    currentClass_ = CLASS_CLASS;
    declare(stmt.name);
    define(stmt.name);

    if (stmt.superclass) {
        if (stmt.name.lexeme == stmt.superclass->name.lexeme) {
            reporter_.error(stmt.superclass->name, "A class can't inherit from itself.");
        }
        currentClass_ = CLASS_SUBCLASS;
        resolve(*stmt.superclass);
        // Methods of a subclass sit inside an extra scope that holds "super".
        beginScope();
        scopes_.back()["super"] = true;
    }

    beginScope();
    scopes_.back()["this"] = true;
    for (std::size_t i = 0; i < stmt.methods.size(); i++) {
        const FunctionStmt& method = *stmt.methods[i];
        resolveFunction(method, method.name.lexeme == "init" ? FN_INITIALIZER : FN_METHOD);
    }
    endScope();

    if (stmt.superclass) endScope();
    currentClass_ = enclosingClass;
}

void Resolver::resolveFunction(const FunctionStmt& function, FunctionKind kind) {
    FunctionKind enclosingFunction = currentFunction_;
    currentFunction_ = kind;
    beginScope();
    for (std::size_t i = 0; i < function.params.size(); i++) {
        declare(function.params[i]);
        define(function.params[i]);
    }
    resolve(function.body);
    endScope();
    currentFunction_ = enclosingFunction;
}

void Resolver::resolve(const Expr& expr) {
    switch (expr.kind) {
        case Expr::VARIABLE: {
            const VariableExpr& e = static_cast<const VariableExpr&>(expr);
            if (!scopes_.empty()) {
                Scope::const_iterator found = scopes_.back().find(e.name.lexeme);
                if (found != scopes_.back().end() && !found->second) {
                    reporter_.error(e.name, "Can't read local variable in its own initializer.");
                }
            }
            resolveLocal(expr, e.name);
            break;
        }
        case Expr::ASSIGN: {
            const AssignExpr& e = static_cast<const AssignExpr&>(expr);
            resolve(*e.value);
            resolveLocal(expr, e.name);
            break;
        }
        case Expr::BINARY: {
            const BinaryExpr& e = static_cast<const BinaryExpr&>(expr);
            resolve(*e.left);
            resolve(*e.right);
            break;
        }
        case Expr::LOGICAL: {
            const LogicalExpr& e = static_cast<const LogicalExpr&>(expr);
            resolve(*e.left);
            resolve(*e.right);
            break;
        }
        case Expr::CALL: {
            const CallExpr& e = static_cast<const CallExpr&>(expr);
            resolve(*e.callee);
            for (std::size_t i = 0; i < e.arguments.size(); i++) resolve(*e.arguments[i]);
            break;
        }
        case Expr::GET:
            resolve(*static_cast<const GetExpr&>(expr).object);
            break;
        case Expr::SET: {
            const SetExpr& e = static_cast<const SetExpr&>(expr);
            resolve(*e.value);
            resolve(*e.object);
            break;
        }
        case Expr::GROUPING:
            resolve(*static_cast<const GroupingExpr&>(expr).expression);
            break;
        case Expr::UNARY:
            resolve(*static_cast<const UnaryExpr&>(expr).right);
            break;
        case Expr::LITERAL:
            break;
        case Expr::THIS: {
            const ThisExpr& e = static_cast<const ThisExpr&>(expr);
            if (currentClass_ == CLASS_NONE) {
                reporter_.error(e.keyword, "Can't use 'this' outside of a class.");
            } else {
                resolveLocal(expr, e.keyword);
            }
            break;
        }
        case Expr::SUPER: {
            const SuperExpr& e = static_cast<const SuperExpr&>(expr);
            if (currentClass_ == CLASS_NONE) {
                reporter_.error(e.keyword, "Can't use 'super' outside of a class.");
            } else if (currentClass_ != CLASS_SUBCLASS) {
                reporter_.error(e.keyword, "Can't use 'super' in a class with no superclass.");
            } else {
                resolveLocal(expr, e.keyword);
            }
            break;
        }
    }
}

// Tells the interpreter how many scopes out the name lives. Nothing found means it's a global.
void Resolver::resolveLocal(const Expr& expr, const Token& name) {
    for (std::size_t i = scopes_.size(); i > 0; i--) {
        if (scopes_[i - 1].count(name.lexeme)) {
            interpreter_.resolve(&expr, static_cast<int>(scopes_.size() - i));
            return;
        }
    }
}

// Declared but not ready yet, so its own initializer can't read it.
void Resolver::declare(const Token& name) {
    if (scopes_.empty()) return;
    Scope& scope = scopes_.back();
    if (scope.count(name.lexeme)) reporter_.error(name, "Already a variable with this name in this scope.");
    scope[name.lexeme] = false;
}

void Resolver::define(const Token& name) {
    if (!scopes_.empty()) scopes_.back()[name.lexeme] = true;
}
