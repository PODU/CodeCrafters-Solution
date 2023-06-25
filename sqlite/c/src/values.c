#include "values.h"

#include <inttypes.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

Value value_null(void) {
    return (Value) { .type = VALUE_NULL };
}

Value value_integer(int64_t integer) {
    return (Value) { .type = VALUE_INTEGER, .integer = integer };
}

Value value_real(double real) {
    return (Value) { .type = VALUE_REAL, .real = real };
}

Value value_text(const char *text, size_t length) {
    return (Value) { .type = VALUE_TEXT, .bytes = (const unsigned char *) text, .length = length };
}

static int sort_class(const Value *value) {
    switch (value->type) {
    case VALUE_NULL:
        return 0;
    case VALUE_INTEGER:
    case VALUE_REAL:
        return 1;
    case VALUE_TEXT:
        return 2;
    default:
        return 3;
    }
}

static double as_double(const Value *number) {
    return number->type == VALUE_INTEGER ? (double) number->integer : number->real;
}

/** Like Java's Double.compare: NaN sorts above everything, and -0.0 below 0.0. */
static int compare_doubles(double a, double b) {
    if (a < b) {
        return -1;
    }
    if (a > b) {
        return 1;
    }
    bool nan_a = isnan(a), nan_b = isnan(b);
    if (nan_a || nan_b) {
        return (int) nan_a - (int) nan_b;
    }
    bool negative_a = signbit(a) != 0, negative_b = signbit(b) != 0;
    return (int) negative_b - (int) negative_a;
}

/** Unsigned, byte by byte, and a prefix sorts first. */
static int compare_bytes(const Value *a, const Value *b) {
    size_t shorter = a->length < b->length ? a->length : b->length;
    int comparison = shorter == 0 ? 0 : memcmp(a->bytes, b->bytes, shorter);
    if (comparison != 0) {
        return comparison < 0 ? -1 : 1;
    }
    return a->length < b->length ? -1 : a->length > b->length ? 1 : 0;
}

int value_compare(const Value *a, const Value *b) {
    int class_a = sort_class(a);
    int class_b = sort_class(b);
    if (class_a != class_b) {
        return class_a < class_b ? -1 : 1;
    }
    switch (a->type) {
    case VALUE_NULL:
        return 0;
    case VALUE_INTEGER:
    case VALUE_REAL:
        if (a->type == VALUE_INTEGER && b->type == VALUE_INTEGER) {
            return a->integer < b->integer ? -1 : a->integer > b->integer ? 1 : 0;
        }
        return compare_doubles(as_double(a), as_double(b));
    default:
        return compare_bytes(a, b);
    }
}

int value_compare_loosely(const Value *a, const Value *b) {
    Value number;
    if (sort_class(a) == 1 && b->type == VALUE_TEXT && value_parse_number(b->bytes, b->length, &number)) {
        return value_compare(a, &number);
    }
    if (a->type == VALUE_TEXT && sort_class(b) == 1 && value_parse_number(a->bytes, a->length, &number)) {
        return value_compare(&number, b);
    }
    return value_compare(a, b);
}

/** Java's String.strip() and the number parsers treat these as whitespace. */
static bool is_space(unsigned char c) {
    return c == ' ' || (c >= 0x09 && c <= 0x0D) || (c >= 0x1C && c <= 0x1F);
}

/** Long.parseLong: an optional sign, then at least one digit, and nothing else. */
static bool parse_long(const char *text, int64_t *value) {
    bool negative = *text == '-';
    if (*text == '-' || *text == '+') {
        text++;
    }
    if (*text == '\0') {
        return false;
    }
    uint64_t limit = negative ? (uint64_t) INT64_MAX + 1 : (uint64_t) INT64_MAX;
    uint64_t magnitude = 0;
    for (; *text != '\0'; text++) {
        if (*text < '0' || *text > '9') {
            return false;
        }
        unsigned digit = (unsigned) (*text - '0');
        if (magnitude > (limit - digit) / 10) {
            return false;
        }
        magnitude = magnitude * 10 + digit;
    }
    *value = negative ? (int64_t) (0 - magnitude) : (int64_t) magnitude;
    return true;
}

static bool is_digit(char c) {
    return c >= '0' && c <= '9';
}

/**
 * Double.parseDouble's decimal form: [sign] digits [. digits] [e [sign] digits],
 * with an optional f or d on the end, or NaN or Infinity. (Its hex form isn't handled.)
 */
static bool parse_double(char *text, double *value) {
    const char *rest = text;
    if (*rest == '-' || *rest == '+') {
        rest++;
    }
    if (strcmp(rest, "NaN") == 0 || strcmp(rest, "Infinity") == 0) {
        *value = strtod(text, NULL);
        return true;
    }
    size_t digits = 0;
    while (is_digit(*rest)) {
        rest++, digits++;
    }
    if (*rest == '.') {
        rest++;
        while (is_digit(*rest)) {
            rest++, digits++;
        }
    }
    if (digits == 0) {
        return false;
    }
    if (*rest == 'e' || *rest == 'E') {
        rest++;
        if (*rest == '-' || *rest == '+') {
            rest++;
        }
        if (!is_digit(*rest)) {
            return false;
        }
        while (is_digit(*rest)) {
            rest++;
        }
    }
    if (*rest != '\0' && strchr("fFdD", *rest) != NULL && rest[1] == '\0') {
        *(char *) rest = '\0'; // strtod doesn't know about the suffix
    }
    if (*rest != '\0') {
        return false;
    }
    *value = strtod(text, NULL);
    return true;
}

bool value_parse_number(const unsigned char *text, size_t length, Value *number) {
    while (length > 0 && is_space(text[0])) {
        text++, length--;
    }
    while (length > 0 && is_space(text[length - 1])) {
        length--;
    }
    if (memchr(text, '\0', length) != NULL) {
        return false;
    }
    char *copy = xstrndup((const char *) text, length);
    int64_t integer;
    double real;
    bool parsed = true;
    if (parse_long(copy, &integer)) {
        *number = value_integer(integer);
    } else if (parse_double(copy, &real)) {
        *number = value_real(real);
    } else {
        parsed = false;
    }
    free(copy);
    return parsed;
}

/**
 * The fewest significant digits that still read back as d, which must be
 * positive and finite, so that d = digits[0].digits[1..] * 10^exponent.
 */
static void shortest_digits(double d, char digits[20], int *exponent) {
    char text[40];
    for (int precision = 1; precision <= 17; precision++) {
        snprintf(text, sizeof text, "%.*e", precision - 1, d);
        if (strtod(text, NULL) == d) {
            break;
        }
    }
    // text looks like "1.2345e+07", or "1e+07" for a single digit.
    size_t count = 0;
    const char *c = text;
    for (; *c != 'e'; c++) {
        if (is_digit(*c)) {
            digits[count++] = *c;
        }
    }
    while (count > 1 && digits[count - 1] == '0') {
        count--;
    }
    digits[count] = '\0';
    *exponent = atoi(c + 1);
}

/**
 * Prints d the way Java's BigDecimal.valueOf(d).toString() does. That's
 * Double.toString's digits, but written out in BigDecimal's own style, so
 * for example 1.0E-4 comes out as 0.00010 and 1.0E15 as 1.0E+15.
 */
static void format_shortest(double d, Buffer *out) {
    if (d < 0) {
        buffer_append_byte(out, '-');
        d = -d;
    }
    char digits[20];
    int exponent;
    shortest_digits(d, digits, &exponent);
    int count = (int) strlen(digits);

    // First Double.toString: plain from 10^-3 up to 10^7, otherwise like 1.234E10.
    // Its digits make BigDecimal's coefficient, and the digits after its point the scale.
    char coefficient[48];
    int length = 0;
    int scale;
    if (exponent >= -3 && exponent < 7) {
        int fraction = 0;
        // The whole-number part, then the fraction, which always has at least one digit.
        // A leading "0." is left out, since BigDecimal would drop it anyway.
        if (exponent >= 0) {
            for (int i = 0; i <= exponent; i++) {
                coefficient[length++] = i < count ? digits[i] : '0';
            }
            for (int i = exponent + 1; i < count; i++) {
                coefficient[length++] = digits[i];
                fraction++;
            }
        } else {
            for (int i = 0; i < -exponent - 1; i++) {
                coefficient[length++] = '0';
                fraction++;
            }
            for (int i = 0; i < count; i++) {
                coefficient[length++] = digits[i];
                fraction++;
            }
        }
        if (fraction == 0) {
            coefficient[length++] = '0';
            fraction = 1;
        }
        scale = fraction;
    } else {
        memcpy(coefficient, digits, (size_t) count);
        length = count;
        if (count == 1) {
            coefficient[length++] = '0'; // "1.0E10" has a digit after the point
        }
        scale = (length - 1) - exponent;
    }

    // BigDecimal drops leading zeros from the coefficient.
    int start = 0;
    while (start < length - 1 && coefficient[start] == '0') {
        start++;
    }
    const char *unscaled = coefficient + start;
    length -= start;

    // Then BigDecimal.toString: plain if the scale is 0, or positive with an
    // exponent of at least -6. Otherwise scientific, like 1.234E+10.
    int adjusted = -scale + (length - 1);
    if (scale == 0) {
        buffer_append(out, unscaled, (size_t) length);
    } else if (scale > 0 && adjusted >= -6) {
        if (length > scale) {
            buffer_append(out, unscaled, (size_t) (length - scale));
            buffer_append_byte(out, '.');
            buffer_append(out, unscaled + length - scale, (size_t) scale);
        } else {
            buffer_append_string(out, "0.");
            for (int i = 0; i < scale - length; i++) {
                buffer_append_byte(out, '0');
            }
            buffer_append(out, unscaled, (size_t) length);
        }
    } else {
        buffer_append_byte(out, (unsigned char) unscaled[0]);
        if (length > 1) {
            buffer_append_byte(out, '.');
            buffer_append(out, unscaled + 1, (size_t) (length - 1));
        }
        char text[16];
        snprintf(text, sizeof text, "E%s%d", adjusted > 0 ? "+" : "", adjusted);
        buffer_append_string(out, text);
    }
}

static void format_real(double d, Buffer *out) {
    if (isinf(d)) {
        buffer_append_string(out, d > 0 ? "Inf" : "-Inf");
        return;
    }
    if (isnan(d)) {
        buffer_append_string(out, "NaN"); // SQLite never stores one: it stores NULL instead
        return;
    }
    // Whole numbers keep a ".0", as in SQLite. Otherwise, print the fewest
    // digits that still give back the same double.
    if (d > -1e15 && d < 1e15 && d == (double) (int64_t) d) {
        char text[32];
        snprintf(text, sizeof text, "%" PRId64 ".0", (int64_t) d);
        buffer_append_string(out, text);
        return;
    }
    format_shortest(d, out);
}

void value_format(const Value *value, Buffer *out) {
    char text[32];
    switch (value->type) {
    case VALUE_NULL:
        break;
    case VALUE_INTEGER:
        snprintf(text, sizeof text, "%" PRId64, value->integer);
        buffer_append_string(out, text);
        break;
    case VALUE_REAL:
        format_real(value->real, out);
        break;
    default:
        buffer_append(out, value->bytes, value->length);
        break;
    }
}
