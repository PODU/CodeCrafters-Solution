package main

import (
	"bytes"
	"cmp"
	"errors"
	"math"
	"strconv"
	"strings"
)

// Comparing and printing column values (nil, int64, float64, string or []byte).

// compareValues is SQLite's sort order: NULL, then numbers, then text, then blobs. Text
// compares byte by byte as UTF-8, which is the default BINARY collation.
func compareValues(a, b any) int {
	classA, classB := sortClass(a), sortClass(b)
	if classA != classB {
		return cmp.Compare(classA, classB)
	}
	switch x := a.(type) {
	case nil:
		return 0
	case int64:
		if y, ok := b.(int64); ok {
			return cmp.Compare(x, y)
		}
		return cmp.Compare(float64(x), toFloat(b))
	case float64:
		return cmp.Compare(x, toFloat(b))
	case string:
		return strings.Compare(x, b.(string))
	case []byte:
		return bytes.Compare(x, b.([]byte))
	}
	panic("can't compare value")
}

func sortClass(value any) int {
	switch value.(type) {
	case nil:
		return 0
	case int64, float64:
		return 1
	case string:
		return 2
	}
	return 3
}

func toFloat(number any) float64 {
	if n, ok := number.(int64); ok {
		return float64(n)
	}
	return number.(float64)
}

// compareLoosely is the comparison for WHERE. Like SQLite comparing a text column with a
// number, text that looks like a number is compared as one.
func compareLoosely(a, b any) int {
	if sortClass(a) == 1 {
		if text, ok := b.(string); ok {
			if number := asNumber(text); number != nil {
				b = number
			}
		}
	} else if text, ok := a.(string); ok && sortClass(b) == 1 {
		if number := asNumber(text); number != nil {
			a = number
		}
	}
	return compareValues(a, b)
}

// asNumber reads text as an int64 or a float64, or returns nil if it isn't a number.
func asNumber(text string) any {
	text = strings.TrimSpace(text)
	if n, err := strconv.ParseInt(text, 10, 64); err == nil {
		return n
	}
	if f, ok := parseFloat(text); ok {
		return f
	}
	return nil
}

// parseFloat is strconv.ParseFloat, except that numbers too big or too small to hold
// still count, as ±Inf or 0.
func parseFloat(text string) (float64, bool) {
	f, err := strconv.ParseFloat(text, 64)
	return f, err == nil || errors.Is(err, strconv.ErrRange)
}

// formatValue formats a value the way the sqlite3 shell prints it: NULL as nothing at all.
func formatValue(value any) string {
	switch v := value.(type) {
	case nil:
		return ""
	case int64:
		return strconv.FormatInt(v, 10)
	case float64:
		return formatReal(v)
	case string:
		return v
	case []byte:
		return string(v)
	}
	panic("can't format value")
}

// formatReal prints a REAL the way SQLite turns one into text, with printf's "%!.15g":
// 15 significant digits with trailing zeros dropped, in scientific notation when the
// exponent is below -4 or 15 and up, and always with a digit after the point. So 1e20 is
// 1.0e+20, 1e-5 is 1.0e-05, 0.1 is 0.1 and 371 is 371.0.
func formatReal(d float64) string {
	if math.IsInf(d, 0) {
		if d > 0 {
			return "Inf"
		}
		return "-Inf"
	}
	if math.IsNaN(d) {
		return "NaN"
	}
	// Go's %g matches C's: the same cut-over to scientific notation, an exponent of at
	// least two digits, and (without the # flag) no trailing zeros.
	text := strconv.FormatFloat(d, 'g', 15, 64)
	mantissa, exponent, scientific := strings.Cut(text, "e")
	if !strings.Contains(mantissa, ".") {
		mantissa += ".0"
	}
	if scientific {
		return mantissa + "e" + exponent
	}
	return mantissa
}
