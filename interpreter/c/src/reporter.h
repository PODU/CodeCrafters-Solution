#ifndef LOX_REPORTER_H
#define LOX_REPORTER_H

#include "token.h"

/* Set once any lexical, syntax or resolver error has been reported. */
extern bool had_error;

void report_line_error(int line, const char *message);
void report_token_error(const Token *token, const char *message);

/* Prints "MESSAGE\n[line N]" to stderr after flushing stdout, then exits with 70. */
void runtime_error(const Token *token, const char *format, ...);

#endif
