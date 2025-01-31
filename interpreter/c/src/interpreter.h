#ifndef LOX_INTERPRETER_H
#define LOX_INTERPRETER_H

#include "ast.h"

/* Sets up the globals (clock). Call once before evaluating or executing. */
void interpreter_init(void);

/* Runtime errors print their report and exit with code 70. */
Value interpret_expression(Expr *expr);
void interpret_program(StmtList *program);

#endif
