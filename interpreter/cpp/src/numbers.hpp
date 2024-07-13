#pragma once
#include <string>

// Lox has one number type, a double, printed three different ways depending on where it shows up.
namespace numbers {
// For tokens and syntax trees: %.6f, trailing zeros trimmed, always a decimal point. 42 is 42.0.
std::string literal(double value);
// For print: shortest round-trip digits, never in exponent form. 42 is 42.
std::string plain(double value);
// For the evaluate command's result (Go's %v): exponent form from 1e6 up and below 1e-4.
std::string compact(double value);
double parse(const std::string& text);
}
