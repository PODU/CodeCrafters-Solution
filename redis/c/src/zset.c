#include "zset.h"

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "util.h"

/* Same as Java's Double.compare for the values we can hold: -0.0 sorts before 0.0. */
static int compare_scores(double a, double b) {
    if (a < b) {
        return -1;
    }
    if (a > b) {
        return 1;
    }
    bool na = signbit(a) != 0;
    bool nb = signbit(b) != 0;
    return na == nb ? 0 : (na ? -1 : 1);
}

static int compare(double score, const char *name, size_t len, const ZMember *m) {
    int c = compare_scores(score, m->score);
    return c != 0 ? c : bytes_cmp(name, len, m->name, m->len);
}

/* The first position whose member is not less than (score, name). */
static size_t lower_bound(const ZSet *z, double score, const char *name, size_t len) {
    size_t lo = 0;
    size_t hi = z->len;
    while (lo < hi) {
        size_t mid = lo + (hi - lo) / 2;
        if (compare(score, name, len, &z->order[mid]) > 0) {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    return lo;
}

void zset_init(ZSet *z) {
    dict_init(&z->scores);
    z->order = NULL;
    z->len = 0;
    z->cap = 0;
}

void zset_free(ZSet *z) {
    dict_clear(&z->scores);
    free(z->scores.buckets);
    free(z->order);
    z->order = NULL;
    z->len = z->cap = 0;
}

static void remove_from_order(ZSet *z, double score, const char *name, size_t len) {
    size_t at = lower_bound(z, score, name, len);
    if (at < z->len && compare(score, name, len, &z->order[at]) == 0) {
        memmove(&z->order[at], &z->order[at + 1], (z->len - at - 1) * sizeof(ZMember));
        z->len--;
    }
}

bool zset_add(ZSet *z, const char *name, size_t len, double score) {
    bool created;
    DictEntry *e = dict_add(&z->scores, name, len, &created);
    if (!created) {
        remove_from_order(z, e->num.d, e->key, e->klen);
    }
    e->num.d = score;
    if (z->len == z->cap) {
        z->cap = z->cap ? z->cap * 2 : 8;
        z->order = xrealloc(z->order, z->cap * sizeof(ZMember));
    }
    size_t at = lower_bound(z, score, e->key, e->klen);
    memmove(&z->order[at + 1], &z->order[at], (z->len - at) * sizeof(ZMember));
    z->order[at].score = score;
    z->order[at].name = e->key;
    z->order[at].len = e->klen;
    z->len++;
    return created;
}

bool zset_remove(ZSet *z, const char *name, size_t len) {
    DictEntry *e = dict_find(&z->scores, name, len);
    if (e == NULL) {
        return false;
    }
    // The order array points into the entry, so take it out of there first.
    remove_from_order(z, e->num.d, name, len);
    dict_remove(&z->scores, name, len);
    return true;
}

bool zset_score(const ZSet *z, const char *name, size_t len, double *score) {
    DictEntry *e = dict_find(&z->scores, name, len);
    if (e == NULL) {
        return false;
    }
    *score = e->num.d;
    return true;
}

long zset_rank(const ZSet *z, const char *name, size_t len) {
    DictEntry *e = dict_find(&z->scores, name, len);
    if (e == NULL) {
        return -1;
    }
    return (long)lower_bound(z, e->num.d, name, len);
}

size_t format_number(double value, char *out) {
    if (isinf(value)) {
        return (size_t)sprintf(out, "%s", value > 0 ? "inf" : "-inf");
    }
    if (value == rint(value) && fabs(value) < 1e17) {
        return (size_t)sprintf(out, "%lld", (long long)value);
    }

    // The fewest significant digits that still read back as exactly this double.
    char sci[64];
    for (int precision = 1; precision <= 17; precision++) {
        snprintf(sci, sizeof sci, "%.*e", precision - 1, value);
        if (strtod(sci, NULL) == value) {
            break;
        }
    }

    // sci looks like "-1.2345e-05": pull out the sign, the digits and the exponent.
    const char *p = sci;
    bool negative = false;
    if (*p == '-') {
        negative = true;
        p++;
    }
    char digits[32];
    size_t ndigits = 0;
    while (*p != '\0' && *p != 'e' && *p != 'E') {
        if (*p >= '0' && *p <= '9' && ndigits < sizeof digits - 1) {
            digits[ndigits++] = *p;
        }
        p++;
    }
    int exponent = (*p == 'e' || *p == 'E') ? atoi(p + 1) : 0;
    while (ndigits > 1 && digits[ndigits - 1] == '0') {
        ndigits--;
    }

    // Now write it out in plain notation: the first digit sits at 10^exponent.
    size_t n = 0;
    if (negative) {
        out[n++] = '-';
    }
    if (exponent < 0) {
        out[n++] = '0';
        out[n++] = '.';
        for (int i = 0; i < -exponent - 1; i++) {
            out[n++] = '0';
        }
        memcpy(out + n, digits, ndigits);
        n += ndigits;
    } else {
        size_t whole = (size_t)exponent + 1;
        for (size_t i = 0; i < whole; i++) {
            out[n++] = i < ndigits ? digits[i] : '0';
        }
        if (ndigits > whole) {
            out[n++] = '.';
            memcpy(out + n, digits + whole, ndigits - whole);
            n += ndigits - whole;
        }
    }
    out[n] = '\0';
    return n;
}
