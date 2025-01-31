#ifndef LOX_RESOLVER_H
#define LOX_RESOLVER_H

#include "ast.h"

/*
 * Runs once over the program before it executes. It records, in each
 * variable-like node, how many scopes out its declaration lives, and
 * reports static errors like returning from top-level code.
 */
void resolve_program(StmtList *program);

#endif
