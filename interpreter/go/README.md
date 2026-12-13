# Lox interpreter in Go

A tree-walking interpreter for Lox (from *Crafting Interpreters*), written for the
CodeCrafters "Build your own Interpreter" challenge. It covers all stages, classes and
inheritance included, and is a port of the Java reference in `../java`.

## Running

```sh
./your_program.sh tokenize file.lox
./your_program.sh parse    file.lox
./your_program.sh evaluate file.lox
./your_program.sh run      file.lox
```

Exit codes: 0 ok, 65 lexical/syntax/resolver error, 70 runtime error.

Local test corpus: `python ../tests/run_tests.py go`.

## Layout (all in `package main`, built from `app/*.go`)

- `main.go` - CLI, the four commands, buffered stdout and exit codes
- `token.go` - token types and the token struct
- `scanner.go` - source text to tokens
- `ast.go` - expression and statement nodes
- `parser.go` - recursive descent parser with panic-mode recovery
- `ast_printer.go` - Lisp-style printer for `parse`
- `resolver.go` - static scope resolution and static errors
- `interpreter.go` - evaluator, Lox value rules
- `environment.go` - scopes
- `callable.go` - functions, native `clock`, classes, instances
- `numbers.go` - number formatting
- `reporter.go` - error reporting, runtime error type

## Number formatting

Lox numbers are float64, printed three ways:

- tokenize/parse literals: `%.6f`, trailing zeros trimmed, at least one decimal (`42.0`)
- `print`: shortest round-trip digits, never in exponent form (`1e21` prints as `1000000000000000000000`)
- `evaluate` result: Go's `%v` style, exponent form when the exponent is below -4 or at least 6 (`1e+06`)
