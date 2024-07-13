#pragma once
#include <memory>
#include <vector>
#include "token.hpp"

// Syntax tree nodes. Each node carries a kind tag; code switches on it and static_casts.
// The resolver keys its depth map by node address, so two identical-looking nodes stay distinct.

struct Expr;
struct Stmt;
typedef std::shared_ptr<Expr> ExprPtr;
typedef std::shared_ptr<Stmt> StmtPtr;

struct Expr {
    enum Kind { ASSIGN, BINARY, CALL, GET, GROUPING, LITERAL, LOGICAL, SET, SUPER, THIS, UNARY, VARIABLE };
    const Kind kind;
    explicit Expr(Kind kind) : kind(kind) {}
    virtual ~Expr() {}
};

struct AssignExpr : Expr {
    Token name; ExprPtr value;
    AssignExpr(const Token& name, const ExprPtr& value) : Expr(ASSIGN), name(name), value(value) {}
};

struct BinaryExpr : Expr {
    ExprPtr left; Token op; ExprPtr right;
    BinaryExpr(const ExprPtr& left, const Token& op, const ExprPtr& right)
        : Expr(BINARY), left(left), op(op), right(right) {}
};

struct CallExpr : Expr {
    ExprPtr callee; Token paren; std::vector<ExprPtr> arguments;
    CallExpr(const ExprPtr& callee, const Token& paren, const std::vector<ExprPtr>& arguments)
        : Expr(CALL), callee(callee), paren(paren), arguments(arguments) {}
};

struct GetExpr : Expr {
    ExprPtr object; Token name;
    GetExpr(const ExprPtr& object, const Token& name) : Expr(GET), object(object), name(name) {}
};

struct GroupingExpr : Expr {
    ExprPtr expression;
    explicit GroupingExpr(const ExprPtr& expression) : Expr(GROUPING), expression(expression) {}
};

struct LiteralExpr : Expr {
    Value value;
    explicit LiteralExpr(const Value& value) : Expr(LITERAL), value(value) {}
};

struct LogicalExpr : Expr {
    ExprPtr left; Token op; ExprPtr right;
    LogicalExpr(const ExprPtr& left, const Token& op, const ExprPtr& right)
        : Expr(LOGICAL), left(left), op(op), right(right) {}
};

struct SetExpr : Expr {
    ExprPtr object; Token name; ExprPtr value;
    SetExpr(const ExprPtr& object, const Token& name, const ExprPtr& value)
        : Expr(SET), object(object), name(name), value(value) {}
};

struct SuperExpr : Expr {
    Token keyword; Token method;
    SuperExpr(const Token& keyword, const Token& method) : Expr(SUPER), keyword(keyword), method(method) {}
};

struct ThisExpr : Expr {
    Token keyword;
    explicit ThisExpr(const Token& keyword) : Expr(THIS), keyword(keyword) {}
};

struct UnaryExpr : Expr {
    Token op; ExprPtr right;
    UnaryExpr(const Token& op, const ExprPtr& right) : Expr(UNARY), op(op), right(right) {}
};

struct VariableExpr : Expr {
    Token name;
    explicit VariableExpr(const Token& name) : Expr(VARIABLE), name(name) {}
};

struct Stmt {
    enum Kind { BLOCK, CLASS, EXPRESSION, FUNCTION, IF, PRINT, RETURN, VAR, WHILE };
    const Kind kind;
    explicit Stmt(Kind kind) : kind(kind) {}
    virtual ~Stmt() {}
};

struct BlockStmt : Stmt {
    std::vector<StmtPtr> statements;
    explicit BlockStmt(const std::vector<StmtPtr>& statements) : Stmt(BLOCK), statements(statements) {}
};

struct FunctionStmt : Stmt {
    Token name; std::vector<Token> params; std::vector<StmtPtr> body;
    FunctionStmt(const Token& name, const std::vector<Token>& params, const std::vector<StmtPtr>& body)
        : Stmt(FUNCTION), name(name), params(params), body(body) {}
};

// superclass is null when the class doesn't extend anything.
struct ClassStmt : Stmt {
    Token name; std::shared_ptr<VariableExpr> superclass; std::vector<std::shared_ptr<FunctionStmt> > methods;
    ClassStmt(const Token& name, const std::shared_ptr<VariableExpr>& superclass,
              const std::vector<std::shared_ptr<FunctionStmt> >& methods)
        : Stmt(CLASS), name(name), superclass(superclass), methods(methods) {}
};

struct ExpressionStmt : Stmt {
    ExprPtr expression;
    explicit ExpressionStmt(const ExprPtr& expression) : Stmt(EXPRESSION), expression(expression) {}
};

// elseBranch is null when there's no else.
struct IfStmt : Stmt {
    ExprPtr condition; StmtPtr thenBranch; StmtPtr elseBranch;
    IfStmt(const ExprPtr& condition, const StmtPtr& thenBranch, const StmtPtr& elseBranch)
        : Stmt(IF), condition(condition), thenBranch(thenBranch), elseBranch(elseBranch) {}
};

struct PrintStmt : Stmt {
    ExprPtr expression;
    explicit PrintStmt(const ExprPtr& expression) : Stmt(PRINT), expression(expression) {}
};

// value is null for a bare return.
struct ReturnStmt : Stmt {
    Token keyword; ExprPtr value;
    ReturnStmt(const Token& keyword, const ExprPtr& value) : Stmt(RETURN), keyword(keyword), value(value) {}
};

// initializer is null for var x;
struct VarStmt : Stmt {
    Token name; ExprPtr initializer;
    VarStmt(const Token& name, const ExprPtr& initializer) : Stmt(VAR), name(name), initializer(initializer) {}
};

struct WhileStmt : Stmt {
    ExprPtr condition; StmtPtr body;
    WhileStmt(const ExprPtr& condition, const StmtPtr& body) : Stmt(WHILE), condition(condition), body(body) {}
};
