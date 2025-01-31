#ifndef LOX_SCANNER_H
#define LOX_SCANNER_H

#include "token.h"

/* Splits source into tokens, reporting bad characters as it goes. Always ends with EOF. */
TokenArray scan_tokens(const char *source, size_t length);

#endif
