#include "parser.hpp"

namespace {
const std::size_t MAX_ARGUMENTS = 255;
}

ExprPtr Parser::parseExpression() {
    try {
        return expression();
    } catch (const ParseError&) {
        return ExprPtr();
    }
}

std::vector<StmtPtr> Parser::parseProgram() {
    std::vector<StmtPtr> statements;
    while (!isAtEnd()) {
        StmtPtr statement = declaration();
        if (statement) statements.push_back(statement);
    }
    return statements;
}

StmtPtr Parser::declaration() {
    try {
        if (match(CLASS)) return classDeclaration();
        if (match(FUN)) return function("function");
        if (match(VAR)) return varDeclaration();
        return statement();
    } catch (const ParseError&) {
        synchronize();
        return StmtPtr();
    }
}

StmtPtr Parser::classDeclaration() {
    Token name = consume(IDENTIFIER, "Expect class name.");
    std::shared_ptr<VariableExpr> superclass;
    if (match(LESS)) {
        consume(IDENTIFIER, "Expect superclass name.");
        superclass = std::make_shared<VariableExpr>(previous());
    }

    consume(LEFT_BRACE, "Expect '{' before class body.");
    std::vector<std::shared_ptr<FunctionStmt> > methods;
    while (!check(RIGHT_BRACE) && !isAtEnd()) {
        methods.push_back(function("method"));
    }
    consume(RIGHT_BRACE, "Expect '}' after class body.");
    return std::make_shared<ClassStmt>(name, superclass, methods);
}

std::shared_ptr<FunctionStmt> Parser::function(const std::string& kind) {
    Token name = consume(IDENTIFIER, "Expect " + kind + " name.");
    consume(LEFT_PAREN, "Expect '(' after " + kind + " name.");
    std::vector<Token> parameters;
    if (!check(RIGHT_PAREN)) {
        do {
            if (parameters.size() >= MAX_ARGUMENTS) {
                error(peek(), "Can't have more than 255 parameters.");
            }
            parameters.push_back(consume(IDENTIFIER, "Expect parameter name."));
        } while (match(COMMA));
    }
    consume(RIGHT_PAREN, "Expect ')' after parameters.");
    consume(LEFT_BRACE, "Expect '{' before " + kind + " body.");
    std::vector<StmtPtr> body = block();
    return std::make_shared<FunctionStmt>(name, parameters, body);
}

StmtPtr Parser::varDeclaration() {
    Token name = consume(IDENTIFIER, "Expect variable name.");
    ExprPtr initializer;
    if (match(EQUAL)) initializer = expression();
    consume(SEMICOLON, "Expect ';' after variable declaration.");
    return std::make_shared<VarStmt>(name, initializer);
}

StmtPtr Parser::statement() {
    if (match(FOR)) return forStatement();
    if (match(IF)) return ifStatement();
    if (match(PRINT)) {
        ExprPtr value = expression();
        consume(SEMICOLON, "Expect ';' after value.");
        return std::make_shared<PrintStmt>(value);
    }
    if (match(RETURN)) return returnStatement();
    if (match(WHILE)) {
        consume(LEFT_PAREN, "Expect '(' after 'while'.");
        ExprPtr condition = expression();
        consume(RIGHT_PAREN, "Expect ')' after condition.");
        StmtPtr body = statement();
        return std::make_shared<WhileStmt>(condition, body);
    }
    if (match(LEFT_BRACE)) return std::make_shared<BlockStmt>(block());
    ExprPtr expr = expression();
    consume(SEMICOLON, "Expect ';' after expression.");
    return std::make_shared<ExpressionStmt>(expr);
}

// There's no for loop at runtime. It becomes a while loop wrapped in a block.
StmtPtr Parser::forStatement() {
    consume(LEFT_PAREN, "Expect '(' after 'for'.");
    StmtPtr initializer;
    if (match(SEMICOLON)) {
        // no initializer
    } else if (match(VAR)) {
        initializer = varDeclaration();
    } else {
        ExprPtr expr = expression();
        consume(SEMICOLON, "Expect ';' after expression.");
        initializer = std::make_shared<ExpressionStmt>(expr);
    }

    ExprPtr condition = check(SEMICOLON) ? ExprPtr(std::make_shared<LiteralExpr>(Value::boolean(true))) : expression();
    consume(SEMICOLON, "Expect ';' after loop condition.");
    ExprPtr increment;
    if (!check(RIGHT_PAREN)) increment = expression();
    consume(RIGHT_PAREN, "Expect ')' after for clauses.");

    StmtPtr body = statement();
    if (increment) {
        std::vector<StmtPtr> parts;
        parts.push_back(body);
        parts.push_back(std::make_shared<ExpressionStmt>(increment));
        body = std::make_shared<BlockStmt>(parts);
    }
    StmtPtr loop = std::make_shared<WhileStmt>(condition, body);
    if (!initializer) return loop;
    std::vector<StmtPtr> parts;
    parts.push_back(initializer);
    parts.push_back(loop);
    return std::make_shared<BlockStmt>(parts);
}

StmtPtr Parser::ifStatement() {
    consume(LEFT_PAREN, "Expect '(' after 'if'.");
    ExprPtr condition = expression();
    consume(RIGHT_PAREN, "Expect ')' after if condition.");
    StmtPtr thenBranch = statement();
    // An else belongs to the nearest if, which is what grabbing it right here does.
    StmtPtr elseBranch;
    if (match(ELSE)) elseBranch = statement();
    return std::make_shared<IfStmt>(condition, thenBranch, elseBranch);
}

StmtPtr Parser::returnStatement() {
    Token keyword = previous();
    ExprPtr value;
    if (!check(SEMICOLON)) value = expression();
    consume(SEMICOLON, "Expect ';' after return value.");
    return std::make_shared<ReturnStmt>(keyword, value);
}

std::vector<StmtPtr> Parser::block() {
    std::vector<StmtPtr> statements;
    while (!check(RIGHT_BRACE) && !isAtEnd()) {
        StmtPtr statement = declaration();
        if (statement) statements.push_back(statement);
    }
    consume(RIGHT_BRACE, "Expect '}' after block.");
    return statements;
}

ExprPtr Parser::expression() {
    return assignment();
}

ExprPtr Parser::assignment() {
    ExprPtr target = orExpr();
    if (match(EQUAL)) {
        Token equals = previous();
        ExprPtr value = assignment(); // right associative: a = b = c
        // We only learn this was an assignment after parsing the left side, so check it's assignable.
        if (target->kind == Expr::VARIABLE) {
            return std::make_shared<AssignExpr>(static_cast<VariableExpr&>(*target).name, value);
        }
        if (target->kind == Expr::GET) {
            GetExpr& get = static_cast<GetExpr&>(*target);
            return std::make_shared<SetExpr>(get.object, get.name, value);
        }
        error(equals, "Invalid assignment target.");
    }
    return target;
}

ExprPtr Parser::orExpr() {
    ExprPtr expr = andExpr();
    while (match(OR)) {
        Token op = previous();
        ExprPtr right = andExpr();
        expr = std::make_shared<LogicalExpr>(expr, op, right);
    }
    return expr;
}

ExprPtr Parser::andExpr() {
    ExprPtr expr = equality();
    while (match(AND)) {
        Token op = previous();
        ExprPtr right = equality();
        expr = std::make_shared<LogicalExpr>(expr, op, right);
    }
    return expr;
}

ExprPtr Parser::equality() {
    ExprPtr expr = comparison();
    while (match(BANG_EQUAL, EQUAL_EQUAL)) {
        Token op = previous();
        ExprPtr right = comparison();
        expr = std::make_shared<BinaryExpr>(expr, op, right);
    }
    return expr;
}

ExprPtr Parser::comparison() {
    ExprPtr expr = term();
    while (match(GREATER, GREATER_EQUAL, LESS, LESS_EQUAL)) {
        Token op = previous();
        ExprPtr right = term();
        expr = std::make_shared<BinaryExpr>(expr, op, right);
    }
    return expr;
}

ExprPtr Parser::term() {
    ExprPtr expr = factor();
    while (match(MINUS, PLUS)) {
        Token op = previous();
        ExprPtr right = factor();
        expr = std::make_shared<BinaryExpr>(expr, op, right);
    }
    return expr;
}

ExprPtr Parser::factor() {
    ExprPtr expr = unary();
    while (match(SLASH, STAR)) {
        Token op = previous();
        ExprPtr right = unary();
        expr = std::make_shared<BinaryExpr>(expr, op, right);
    }
    return expr;
}

ExprPtr Parser::unary() {
    if (match(BANG, MINUS)) {
        Token op = previous();
        ExprPtr right = unary();
        return std::make_shared<UnaryExpr>(op, right);
    }
    return call();
}

ExprPtr Parser::call() {
    ExprPtr expr = primary();
    while (true) {
        if (match(LEFT_PAREN)) {
            expr = finishCall(expr);
        } else if (match(DOT)) {
            Token name = consume(IDENTIFIER, "Expect property name after '.'.");
            expr = std::make_shared<GetExpr>(expr, name);
        } else {
            return expr;
        }
    }
}

ExprPtr Parser::finishCall(const ExprPtr& callee) {
    std::vector<ExprPtr> arguments;
    if (!check(RIGHT_PAREN)) {
        do {
            if (arguments.size() >= MAX_ARGUMENTS) {
                error(peek(), "Can't have more than 255 arguments.");
            }
            arguments.push_back(expression());
        } while (match(COMMA));
    }
    Token paren = consume(RIGHT_PAREN, "Expect ')' after arguments.");
    return std::make_shared<CallExpr>(callee, paren, arguments);
}

ExprPtr Parser::primary() {
    if (match(FALSE)) return std::make_shared<LiteralExpr>(Value::boolean(false));
    if (match(TRUE)) return std::make_shared<LiteralExpr>(Value::boolean(true));
    if (match(NIL)) return std::make_shared<LiteralExpr>(Value());
    if (match(NUMBER, STRING)) return std::make_shared<LiteralExpr>(previous().literal);
    if (match(SUPER)) {
        Token keyword = previous();
        consume(DOT, "Expect '.' after 'super'.");
        Token method = consume(IDENTIFIER, "Expect superclass method name.");
        return std::make_shared<SuperExpr>(keyword, method);
    }
    if (match(THIS)) return std::make_shared<ThisExpr>(previous());
    if (match(IDENTIFIER)) return std::make_shared<VariableExpr>(previous());
    if (match(LEFT_PAREN)) {
        ExprPtr expr = expression();
        consume(RIGHT_PAREN, "Expect ')' after expression.");
        return std::make_shared<GroupingExpr>(expr);
    }
    throw error(peek(), "Expect expression.");
}

bool Parser::match(TokenType type) {
    if (check(type)) {
        advance();
        return true;
    }
    return false;
}

bool Parser::match(TokenType a, TokenType b) {
    return match(a) || match(b);
}

bool Parser::match(TokenType a, TokenType b, TokenType c, TokenType d) {
    return match(a) || match(b) || match(c) || match(d);
}

const Token& Parser::consume(TokenType type, const std::string& message) {
    if (check(type)) return advance();
    throw error(peek(), message);
}

bool Parser::check(TokenType type) const {
    return !isAtEnd() && peek().type == type;
}

const Token& Parser::advance() {
    if (!isAtEnd()) current_++;
    return previous();
}

bool Parser::isAtEnd() const {
    return peek().type == END_OF_FILE;
}

const Token& Parser::peek() const {
    return tokens_[current_];
}

const Token& Parser::previous() const {
    return tokens_[current_ - 1];
}

// Reports the error and hands back an exception, for the caller to throw if it needs to unwind.
Parser::ParseError Parser::error(const Token& token, const std::string& message) {
    reporter_.error(token, message);
    return ParseError();
}

// Skips tokens until we're probably at the start of a fresh statement.
void Parser::synchronize() {
    advance();
    while (!isAtEnd()) {
        if (previous().type == SEMICOLON) return;
        switch (peek().type) {
            case CLASS: case FUN: case VAR: case FOR: case IF: case WHILE: case PRINT: case RETURN:
                return;
            default:
                advance();
        }
    }
}
