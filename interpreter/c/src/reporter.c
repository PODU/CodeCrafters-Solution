#include "reporter.h"

#include <stdarg.h>

bool had_error = false;

void report_line_error(int line, const char *message) {
    fprintf(stderr, "[line %d] Error: %s\n", line, message);
    had_error = true;
}

void report_token_error(const Token *token, const char *message) {
    if (token->type == TOKEN_EOF) {
        fprintf(stderr, "[line %d] Error at end: %s\n", token->line, message);
    } else {
        fprintf(stderr, "[line %d] Error at '", token->line);
        fwrite(token->lexeme, 1, token->lexeme_length, stderr);
        fprintf(stderr, "': %s\n", message);
    }
    had_error = true;
}

void runtime_error(const Token *token, const char *format, ...) {
    fflush(stdout); /* whatever the program printed before failing comes first */
    va_list args;
    va_start(args, format);
    vfprintf(stderr, format, args);
    va_end(args);
    fprintf(stderr, "\n[line %d]\n", token->line);
    fflush(stderr);
    exit(70);
}
