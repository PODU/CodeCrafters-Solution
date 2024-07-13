#pragma once
#include <string>
#include "value.hpp"

enum TokenType {
    // Punctuation
    LEFT_PAREN, RIGHT_PAREN, LEFT_BRACE, RIGHT_BRACE,
    COMMA, DOT, MINUS, PLUS, SEMICOLON, SLASH, STAR,
    // Operators that might be one or two characters
    BANG, BANG_EQUAL, EQUAL, EQUAL_EQUAL,
    GREATER, GREATER_EQUAL, LESS, LESS_EQUAL,
    // Literals
    IDENTIFIER, STRING, NUMBER,
    // Keywords
    AND, CLASS, ELSE, FALSE, FUN, FOR, IF, NIL, OR,
    PRINT, RETURN, SUPER, THIS, TRUE, VAR, WHILE,
    END_OF_FILE
};

const char* tokenTypeName(TokenType type);

// literal holds the value of number and string tokens, and is nil for everything else.
struct Token {
    TokenType type;
    std::string lexeme;
    Value literal;
    int line;

    Token() : type(END_OF_FILE), line(0) {}
    Token(TokenType type, const std::string& lexeme, const Value& literal, int line)
        : type(type), lexeme(lexeme), literal(literal), line(line) {}
};
