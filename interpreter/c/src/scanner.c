#include "scanner.h"

#include "reporter.h"

static const char *const TYPE_NAMES[] = {
    "LEFT_PAREN", "RIGHT_PAREN", "LEFT_BRACE", "RIGHT_BRACE",
    "COMMA", "DOT", "MINUS", "PLUS", "SEMICOLON", "SLASH", "STAR",
    "BANG", "BANG_EQUAL", "EQUAL", "EQUAL_EQUAL", "GREATER", "GREATER_EQUAL", "LESS", "LESS_EQUAL",
    "IDENTIFIER", "STRING", "NUMBER",
    "AND", "CLASS", "ELSE", "FALSE", "FUN", "FOR", "IF", "NIL", "OR",
    "PRINT", "RETURN", "SUPER", "THIS", "TRUE", "VAR", "WHILE",
    "EOF",
};

const char *token_type_name(TokenType type) {
    return TYPE_NAMES[type];
}

static const struct {
    const char *word;
    TokenType type;
} KEYWORDS[] = {
    {"and", TOKEN_AND}, {"class", TOKEN_CLASS}, {"else", TOKEN_ELSE}, {"false", TOKEN_FALSE},
    {"for", TOKEN_FOR}, {"fun", TOKEN_FUN}, {"if", TOKEN_IF}, {"nil", TOKEN_NIL},
    {"or", TOKEN_OR}, {"print", TOKEN_PRINT}, {"return", TOKEN_RETURN}, {"super", TOKEN_SUPER},
    {"this", TOKEN_THIS}, {"true", TOKEN_TRUE}, {"var", TOKEN_VAR}, {"while", TOKEN_WHILE},
};

typedef struct {
    const char *source;
    size_t length;
    size_t start;
    size_t current;
    int line;
    TokenArray tokens;
} Scanner;

static bool is_at_end(Scanner *s) {
    return s->current >= s->length;
}

static char advance(Scanner *s) {
    return s->source[s->current++];
}

static char peek(Scanner *s) {
    return is_at_end(s) ? '\0' : s->source[s->current];
}

static char peek_next(Scanner *s) {
    return s->current + 1 >= s->length ? '\0' : s->source[s->current + 1];
}

static bool match(Scanner *s, char expected) {
    if (is_at_end(s) || s->source[s->current] != expected) {
        return false;
    }
    s->current++;
    return true;
}

static bool is_digit(char c) {
    return c >= '0' && c <= '9';
}

static bool is_alpha(char c) {
    return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_';
}

static Token *add(Scanner *s, TokenType type) {
    Token token;
    memset(&token, 0, sizeof token);
    token.type = type;
    token.lexeme_length = s->current - s->start;
    token.lexeme = intern(s->source + s->start, token.lexeme_length);
    token.line = s->line;
    LIST_PUSH(s->tokens, token);
    return &s->tokens.items[s->tokens.count - 1];
}

static void string(Scanner *s) {
    while (peek(s) != '"' && !is_at_end(s)) {
        if (peek(s) == '\n') {
            s->line++; /* strings may span lines */
        }
        advance(s);
    }
    if (is_at_end(s)) {
        report_line_error(s->line, "Unterminated string.");
        return;
    }
    advance(s); /* the closing quote */
    Token *token = add(s, TOKEN_STRING);
    token->string = token->lexeme + 1;
    token->string_length = token->lexeme_length - 2;
}

static void number(Scanner *s) {
    while (is_digit(peek(s))) {
        advance(s);
    }
    /* A dot only belongs to the number if a digit follows it, so 123. is 123 then a DOT. */
    if (peek(s) == '.' && is_digit(peek_next(s))) {
        advance(s);
        while (is_digit(peek(s))) {
            advance(s);
        }
    }
    Token *token = add(s, TOKEN_NUMBER);
    token->number = strtod(token->lexeme, NULL);
}

static void identifier(Scanner *s) {
    while (is_alpha(peek(s)) || is_digit(peek(s))) {
        advance(s);
    }
    size_t length = s->current - s->start;
    TokenType type = TOKEN_IDENTIFIER;
    for (size_t i = 0; i < sizeof KEYWORDS / sizeof KEYWORDS[0]; i++) {
        if (strlen(KEYWORDS[i].word) == length && memcmp(KEYWORDS[i].word, s->source + s->start, length) == 0) {
            type = KEYWORDS[i].type;
            break;
        }
    }
    add(s, type);
}

static void unexpected(Scanner *s, char c) {
    /* Report a whole UTF-8 sequence as one character. */
    if ((unsigned char)c >= 0xC0) {
        while (!is_at_end(s) && ((unsigned char)peek(s) & 0xC0) == 0x80) {
            advance(s);
        }
    }
    StrBuf message = {0};
    sb_puts(&message, "Unexpected character: ");
    sb_append(&message, s->source + s->start, s->current - s->start);
    report_line_error(s->line, message.data);
    free(message.data);
}

static void scan_token(Scanner *s) {
    char c = advance(s);
    switch (c) {
        case '(': add(s, TOKEN_LEFT_PAREN); break;
        case ')': add(s, TOKEN_RIGHT_PAREN); break;
        case '{': add(s, TOKEN_LEFT_BRACE); break;
        case '}': add(s, TOKEN_RIGHT_BRACE); break;
        case ',': add(s, TOKEN_COMMA); break;
        case '.': add(s, TOKEN_DOT); break;
        case '-': add(s, TOKEN_MINUS); break;
        case '+': add(s, TOKEN_PLUS); break;
        case ';': add(s, TOKEN_SEMICOLON); break;
        case '*': add(s, TOKEN_STAR); break;
        case '!': add(s, match(s, '=') ? TOKEN_BANG_EQUAL : TOKEN_BANG); break;
        case '=': add(s, match(s, '=') ? TOKEN_EQUAL_EQUAL : TOKEN_EQUAL); break;
        case '<': add(s, match(s, '=') ? TOKEN_LESS_EQUAL : TOKEN_LESS); break;
        case '>': add(s, match(s, '=') ? TOKEN_GREATER_EQUAL : TOKEN_GREATER); break;
        case '/':
            if (match(s, '/')) {
                while (peek(s) != '\n' && !is_at_end(s)) {
                    advance(s); /* a comment runs to the end of the line */
                }
            } else {
                add(s, TOKEN_SLASH);
            }
            break;
        case ' ':
        case '\r':
        case '\t':
            break;
        case '\n':
            s->line++;
            break;
        case '"':
            string(s);
            break;
        default:
            if (is_digit(c)) {
                number(s);
            } else if (is_alpha(c)) {
                identifier(s);
            } else {
                unexpected(s, c);
            }
            break;
    }
}

TokenArray scan_tokens(const char *source, size_t length) {
    Scanner s;
    memset(&s, 0, sizeof s);
    s.source = source;
    s.length = length;
    s.line = 1;
    while (!is_at_end(&s)) {
        s.start = s.current;
        scan_token(&s);
    }
    s.start = s.current;
    Token *eof = add(&s, TOKEN_EOF);
    eof->lexeme = intern("", 0);
    eof->lexeme_length = 0;
    return s.tokens;
}
