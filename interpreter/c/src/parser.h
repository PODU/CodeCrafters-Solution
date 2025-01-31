#ifndef LOX_PARSER_H
#define LOX_PARSER_H

#include "ast.h"

/* For the parse and evaluate commands: one expression. NULL after an error. */
Expr *parse_expression(TokenArray *tokens);

/* The whole program. Bad declarations are reported and skipped. */
StmtList parse_program(TokenArray *tokens);

#endif
