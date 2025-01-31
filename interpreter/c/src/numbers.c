#include "numbers.h"

#include <math.h>

void number_literal(double value, char *buffer) {
    snprintf(buffer, NUMBER_BUFFER_SIZE, "%.6f", value);
    size_t length = strlen(buffer);
    while (length > 0 && buffer[length - 1] == '0') {
        length--;
    }
    if (length > 0 && buffer[length - 1] == '.') {
        buffer[length++] = '0';
    }
    buffer[length] = '\0';
}

/* Writes NaN/+Inf/-Inf or a signed zero and returns true, or returns false for other values. */
static bool special(double value, char *buffer) {
    if (isnan(value)) {
        strcpy(buffer, "NaN");
    } else if (isinf(value)) {
        strcpy(buffer, value > 0 ? "+Inf" : "-Inf");
    } else if (value == 0) {
        strcpy(buffer, signbit(value) ? "-0" : "0");
    } else {
        return false;
    }
    return true;
}

/*
 * The shortest digit string that reads back as the same (finite, nonzero,
 * positive) double, with the decimal exponent of its first digit:
 * value = 0.d1d2d3... * 10^(exponent + 1).
 */
static void shortest_digits(double value, char *digits, int *exponent) {
    char text[64];
    for (int precision = 0; precision <= 16; precision++) {
        snprintf(text, sizeof text, "%.*e", precision, value);
        if (strtod(text, NULL) == value) {
            break;
        }
    }
    /* text looks like d.ddde+XX */
    int count = 0;
    const char *p = text;
    for (; *p != 'e' && *p != '\0'; p++) {
        if (*p >= '0' && *p <= '9') {
            digits[count++] = *p;
        }
    }
    while (count > 1 && digits[count - 1] == '0') {
        count--;
    }
    digits[count] = '\0';
    *exponent = *p == 'e' ? atoi(p + 1) : 0;
}

static void plain_from_digits(bool negative, const char *digits, int exponent, char *buffer) {
    int count = (int)strlen(digits);
    char *out = buffer;
    if (negative) {
        *out++ = '-';
    }
    if (exponent < 0) {
        *out++ = '0';
        *out++ = '.';
        for (int i = 0; i < -exponent - 1; i++) {
            *out++ = '0';
        }
        memcpy(out, digits, (size_t)count);
        out += count;
    } else if (count <= exponent + 1) {
        memcpy(out, digits, (size_t)count);
        out += count;
        for (int i = count; i < exponent + 1; i++) {
            *out++ = '0';
        }
    } else {
        memcpy(out, digits, (size_t)exponent + 1);
        out += exponent + 1;
        *out++ = '.';
        memcpy(out, digits + exponent + 1, (size_t)(count - exponent - 1));
        out += count - exponent - 1;
    }
    *out = '\0';
}

void number_plain(double value, char *buffer) {
    if (special(value, buffer)) {
        return;
    }
    char digits[32];
    int exponent;
    shortest_digits(fabs(value), digits, &exponent);
    plain_from_digits(value < 0, digits, exponent, buffer);
}

void number_compact(double value, char *buffer) {
    if (special(value, buffer)) {
        return;
    }
    char digits[32];
    int exponent;
    shortest_digits(fabs(value), digits, &exponent);
    if (exponent >= -4 && exponent < 6) {
        plain_from_digits(value < 0, digits, exponent, buffer);
        return;
    }
    char *out = buffer;
    if (value < 0) {
        *out++ = '-';
    }
    *out++ = digits[0];
    if (digits[1] != '\0') {
        *out++ = '.';
        size_t rest = strlen(digits + 1);
        memcpy(out, digits + 1, rest);
        out += rest;
    }
    snprintf(out, 16, "e%c%02d", exponent < 0 ? '-' : '+', exponent < 0 ? -exponent : exponent);
}
