package main

import (
	"math"
	"strconv"
	"strings"
)

// literalNumber formats numbers for tokens and syntax trees: six decimals, trailing zeros trimmed,
// always a decimal point. 42 is 42.0.
func literalNumber(v float64) string {
	s := strconv.FormatFloat(v, 'f', 6, 64)
	s = strings.TrimRight(s, "0")
	if strings.HasSuffix(s, ".") {
		s += "0"
	}
	return s
}

// shortestDigits returns the sign, the shortest round-trip digits (no trailing zeros) and the
// decimal exponent of the first digit.
func shortestDigits(v float64) (neg bool, digits string, exp int) {
	s := strconv.FormatFloat(v, 'e', -1, 64) // like -1.2345e+06
	if s[0] == '-' {
		neg = true
		s = s[1:]
	}
	e := strings.IndexByte(s, 'e')
	exp, _ = strconv.Atoi(s[e+1:])
	digits = strings.TrimRight(strings.Replace(s[:e], ".", "", 1), "0")
	if digits == "" {
		digits = "0"
	}
	return
}

// specialNumber handles the values every format prints the same way: NaN, the infinities and zeros.
func specialNumber(v float64) (string, bool) {
	switch {
	case math.IsNaN(v):
		return "NaN", true
	case math.IsInf(v, 1):
		return "+Inf", true
	case math.IsInf(v, -1):
		return "-Inf", true
	case v == 0:
		if math.Signbit(v) {
			return "-0", true
		}
		return "0", true
	}
	return "", false
}

// plainNumber formats numbers for print: shortest round-trip digits, never in exponent form.
func plainNumber(v float64) string {
	if s, ok := specialNumber(v); ok {
		return s
	}
	neg, digits, exp := shortestDigits(v)
	var b strings.Builder
	if neg {
		b.WriteByte('-')
	}
	n := len(digits)
	switch {
	case exp < 0:
		b.WriteString("0.")
		b.WriteString(strings.Repeat("0", -exp-1))
		b.WriteString(digits)
	case exp+1 >= n:
		b.WriteString(digits)
		b.WriteString(strings.Repeat("0", exp+1-n))
	default:
		b.WriteString(digits[:exp+1])
		b.WriteByte('.')
		b.WriteString(digits[exp+1:])
	}
	return b.String()
}

// compactNumber formats the result of the evaluate command like Go's %v: the same shortest digits,
// but in exponent form from a million up and below 0.0001, as in 1e+06 or 1e-05.
func compactNumber(v float64) string {
	if s, ok := specialNumber(v); ok {
		return s
	}
	neg, digits, exp := shortestDigits(v)
	if exp >= -4 && exp < 6 {
		return plainNumber(v)
	}
	var b strings.Builder
	if neg {
		b.WriteByte('-')
	}
	b.WriteByte(digits[0])
	if len(digits) > 1 {
		b.WriteByte('.')
		b.WriteString(digits[1:])
	}
	b.WriteByte('e')
	if exp < 0 {
		b.WriteByte('-')
		exp = -exp
	} else {
		b.WriteByte('+')
	}
	if exp < 10 {
		b.WriteByte('0')
	}
	b.WriteString(strconv.Itoa(exp))
	return b.String()
}

// describeLiteral is what tokenize prints in the literal column.
func describeLiteral(literal any) string {
	switch v := literal.(type) {
	case float64:
		return literalNumber(v)
	case string:
		return v
	}
	return "null"
}
