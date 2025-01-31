#ifndef LOX_TOKEN_H
#define LOX_TOKEN_H

#include "common.h"

typedef enum {
    /* Punctuation */
    TOKEN_LEFT_PAREN, TOKEN_RIGHT_PAREN, TOKEN_LEFT_BRACE, TOKEN_RIGHT_BRACE,
    TOKEN_COMMA, TOKEN_DOT, TOKEN_MINUS, TOKEN_PLUS, TOKEN_SEMICOLON, TOKEN_SLASH, TOKEN_STAR,

    /* Operators that might be one or two characters */
    TOKEN_BANG, TOKEN_BANG_EQUAL,
    TOKEN_EQUAL, TOKEN_EQUAL_EQUAL,
    TOKEN_GREATER, TOKEN_GREATER_EQUAL,
    TOKEN_LESS, TOKEN_LESS_EQUAL,

    /* Literals */
    TOKEN_IDENTIFIER, TOKEN_STRING, TOKEN_NUMBER,

    /* Keywords */
    TOKEN_AND, TOKEN_CLASS, TOKEN_ELSE, TOKEN_FALSE, TOKEN_FUN, TOKEN_FOR, TOKEN_IF, TOKEN_NIL, TOKEN_OR,
    TOKEN_PRINT, TOKEN_RETURN, TOKEN_SUPER, TOKEN_THIS, TOKEN_TRUE, TOKEN_VAR, TOKEN_WHILE,

    TOKEN_EOF
} TokenType;

/*
 * lexeme is interned. For STRING tokens, string/string_length hold the
 * contents without quotes; for NUMBER tokens, number holds the value.
 */
typedef struct {
    TokenType type;
    const char *lexeme;
    size_t lexeme_length;
    int line;
    double number;
    const char *string;
    size_t string_length;
} Token;

typedef struct {
    Token *items;
    int count;
    int capacity;
} TokenArray;

const char *token_type_name(TokenType type);

#endif
