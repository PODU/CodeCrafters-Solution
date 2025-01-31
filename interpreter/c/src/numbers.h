#ifndef LOX_NUMBERS_H
#define LOX_NUMBERS_H

#include "common.h"

/*
 * Lox has one number type, a double, printed three ways. Each writes into
 * a buffer of at least NUMBER_BUFFER_SIZE bytes.
 */
#define NUMBER_BUFFER_SIZE 512

/* Tokens and syntax trees: six decimals, trailing zeros trimmed, always a '.'. 42 is 42.0. */
void number_literal(double value, char *buffer);

/* print: shortest round-trip digits, never exponent form. 42 is 42. */
void number_plain(double value, char *buffer);

/* evaluate's result (Go's %v): like plain, but exponent form when exponent < -4 or >= 6. */
void number_compact(double value, char *buffer);

#endif
