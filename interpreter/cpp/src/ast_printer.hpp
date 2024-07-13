#pragma once
#include <string>
#include "ast.hpp"

// Prints an expression in Lisp style, like (* (- 1.0) (group 2.0)), for the parse command.
std::string printAst(const Expr& expr);
