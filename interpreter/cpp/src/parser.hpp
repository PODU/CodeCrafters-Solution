#pragma once
#include <string>
#include <vector>
#include "ast.hpp"
#include "reporter.hpp"

// A recursive descent parser: one method per grammar rule, from lowest precedence (assignment) down to
// the tightest (primary). After an error it skips ahead to the next statement, so one mistake doesn't
// hide the others.
class Parser {
public:
    Parser(const std::vector<Token>& tokens, Reporter& reporter) : tokens_(tokens), reporter_(reporter) {}

    // For the parse and evaluate commands, where the input is one expression. Null after an error.
    ExprPtr parseExpression();
    std::vector<StmtPtr> parseProgram();

private:
    struct ParseError {};

    StmtPtr declaration();
    StmtPtr classDeclaration();
    std::shared_ptr<FunctionStmt> function(const std::string& kind);
    StmtPtr varDeclaration();
    StmtPtr statement();
    StmtPtr forStatement();
    StmtPtr ifStatement();
    StmtPtr returnStatement();
    std::vector<StmtPtr> block();

    ExprPtr expression();
    ExprPtr assignment();
    ExprPtr orExpr();
    ExprPtr andExpr();
    ExprPtr equality();
    ExprPtr comparison();
    ExprPtr term();
    ExprPtr factor();
    ExprPtr unary();
    ExprPtr call();
    ExprPtr finishCall(const ExprPtr& callee);
    ExprPtr primary();

    bool match(TokenType type);
    bool match(TokenType a, TokenType b);
    bool match(TokenType a, TokenType b, TokenType c, TokenType d);
    const Token& consume(TokenType type, const std::string& message);
    bool check(TokenType type) const;
    const Token& advance();
    bool isAtEnd() const;
    const Token& peek() const;
    const Token& previous() const;
    ParseError error(const Token& token, const std::string& message);
    void synchronize();

    const std::vector<Token>& tokens_;
    Reporter& reporter_;
    std::size_t current_ = 0;
};
