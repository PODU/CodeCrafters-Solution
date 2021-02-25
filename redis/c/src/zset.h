#ifndef REDIS_ZSET_H
#define REDIS_ZSET_H

#include <stdbool.h>
#include <stddef.h>

#include "dict.h"

/* A member as kept in score order. name points at the key inside the scores dict. */
typedef struct {
    double score;
    const char *name;
    size_t len;
} ZMember;

/* Members ordered by score, with ties broken by name. */
typedef struct {
    Dict scores;    /* name -> score (in num.d) */
    ZMember *order; /* sorted */
    size_t len, cap;
} ZSet;

void zset_init(ZSet *z);
void zset_free(ZSet *z);
/* True when the member is new, false when only its score changed. */
bool zset_add(ZSet *z, const char *name, size_t len, double score);
bool zset_remove(ZSet *z, const char *name, size_t len);
bool zset_score(const ZSet *z, const char *name, size_t len, double *score);
/* Zero-based position, or -1 when the member isn't here. */
long zset_rank(const ZSet *z, const char *name, size_t len);

/*
 * Prints a double the way Redis does: no exponent, no trailing ".0", and just
 * enough digits to read back the same number. out needs room for 400 bytes.
 */
size_t format_number(double value, char *out);

#endif
