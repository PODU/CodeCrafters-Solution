#pragma once
#include <map>
#include <string>
#include <vector>
#include "ast.hpp"
#include "interpreter.hpp"
#include "reporter.hpp"

// Runs once over the program before it executes. It works out, for every variable use, how many scopes
// out its declaration lives, and catches mistakes like returning from top-level code.
class Resolver {
public:
    Resolver(Interpreter& interpreter, Reporter& reporter) : interpreter_(interpreter), reporter_(reporter) {}
    void resolve(const std::vector<StmtPtr>& statements);

private:
    enum FunctionKind { FN_NONE, FN_FUNCTION, FN_METHOD, FN_INITIALIZER };
    enum ClassKind { CLASS_NONE, CLASS_CLASS, CLASS_SUBCLASS };
    // Each scope maps a name to whether its initializer has finished. Globals aren't tracked.
    typedef std::map<std::string, bool> Scope;

    void resolve(const Stmt& stmt);
    void resolve(const Expr& expr);
    void resolveClass(const ClassStmt& stmt);
    void resolveFunction(const FunctionStmt& function, FunctionKind kind);
    void resolveLocal(const Expr& expr, const Token& name);
    void beginScope() { scopes_.push_back(Scope()); }
    void endScope() { scopes_.pop_back(); }
    void declare(const Token& name);
    void define(const Token& name);

    Interpreter& interpreter_;
    Reporter& reporter_;
    std::vector<Scope> scopes_; // innermost scope last
    FunctionKind currentFunction_ = FN_NONE;
    ClassKind currentClass_ = CLASS_NONE;
};
