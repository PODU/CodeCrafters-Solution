#pragma once
#include <memory>
#include <string>
#include <unordered_map>
#include <vector>
#include "ast.hpp"
#include "environment.hpp"
#include "runtime.hpp"

// Walks the syntax tree and runs it. Printed text is appended to `out`.
class Interpreter {
public:
    // How a statement finished. On RETURNED, the value is waiting in returnValue().
    enum Completion { COMPLETED, RETURNED };

    explicit Interpreter(std::string& out);

    void execute(const std::vector<StmtPtr>& program);
    Completion executeBlock(const std::vector<StmtPtr>& statements, const std::shared_ptr<Environment>& scope);
    Value evaluate(const Expr& expr);
    // Called by the resolver for every variable that isn't a global.
    void resolve(const Expr* expr, int depth) { localDepths_[expr] = depth; }
    const Value& returnValue() const { return returnValue_; }

private:
    Completion execute(const Stmt& stmt);
    void defineClass(const ClassStmt& stmt);
    Value unary(const UnaryExpr& expr);
    Value binary(const BinaryExpr& expr);
    Value call(const CallExpr& expr);
    Value superMethod(const SuperExpr& expr);
    Value lookUp(const Token& name, const Expr& expr);

    std::shared_ptr<Environment> globals_;
    std::shared_ptr<Environment> environment_;
    std::string& out_;
    Value returnValue_; // set by a return statement, read by the function that ran it
    int callDepth_;     // Lox calls in progress, capped so runaway recursion is an error, not a crash
    // Keyed by node identity: two identical "a" expressions can live in different scopes.
    std::unordered_map<const Expr*, int> localDepths_;
};
