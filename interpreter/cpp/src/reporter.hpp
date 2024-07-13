#pragma once
#include <string>
#include "token.hpp"

// An error while the program runs. The token gives the line number for the report.
struct RuntimeError {
    Token token;
    std::string message;
    RuntimeError(const Token& token, const std::string& message) : token(token), message(message) {}
};

// Prints compile and runtime errors in the expected format and remembers whether there were any.
class Reporter {
public:
    Reporter() : hadError(false) {}
    bool hadError;
    void error(int line, const std::string& message);
    void error(const Token& token, const std::string& message);
    void runtimeError(const RuntimeError& error);

private:
    void report(int line, const std::string& where, const std::string& message);
};

// Writes straight to stderr (unbuffered).
void writeErr(const std::string& text);
