#include "reporter.hpp"
#include <cstdio>
#include <sstream>

void writeErr(const std::string& text) {
    std::fwrite(text.data(), 1, text.size(), stderr);
    std::fflush(stderr);
}

void Reporter::error(int line, const std::string& message) {
    report(line, "", message);
}

void Reporter::error(const Token& token, const std::string& message) {
    if (token.type == END_OF_FILE) {
        report(token.line, " at end", message);
    } else {
        report(token.line, " at '" + token.lexeme + "'", message);
    }
}

void Reporter::runtimeError(const RuntimeError& error) {
    std::ostringstream text;
    text << error.message << "\n[line " << error.token.line << "]\n";
    writeErr(text.str());
}

void Reporter::report(int line, const std::string& where, const std::string& message) {
    std::ostringstream text;
    text << "[line " << line << "] Error" << where << ": " << message << "\n";
    writeErr(text.str());
    hadError = true;
}
