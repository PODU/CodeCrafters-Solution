#pragma once
#include <string>
#include <vector>
#include "reporter.hpp"
#include "token.hpp"

// Splits source text into tokens. Bad characters are reported and skipped, so scanning always reaches the end.
class Scanner {
public:
    Scanner(const std::string& source, Reporter& reporter) : source_(source), reporter_(reporter) {}
    std::vector<Token> scanTokens();

private:
    void scanToken();
    void string();
    void number();
    void identifier();
    bool match(char expected);
    char peek() const;
    char peekNext() const;
    char advance() { return source_[current_++]; }
    bool isAtEnd() const { return current_ >= source_.size(); }
    void add(TokenType type, const Value& literal = Value());

    const std::string& source_;
    Reporter& reporter_;
    std::vector<Token> tokens_;
    std::size_t start_ = 0;
    std::size_t current_ = 0;
    int line_ = 1;
};
