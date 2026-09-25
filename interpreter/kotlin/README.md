# Lox interpreter in Kotlin

A tree-walking interpreter for Lox (CodeCrafters "Build your own Interpreter", all stages including
classes and inheritance). It is a port of the Java reference in `../java/`, and its stdout, stderr and
exit codes match it.

## Running

    ./your_program.sh tokenize|parse|evaluate|run <file.lox>

Exit codes: 0 ok, 65 for lexical, syntax or resolver errors, 70 for runtime errors.

Local tests (compiles with the Kotlin compiler bundled with Android Studio, see `../tests/run_tests.py`):

    python ../tests/run_tests.py kotlin

## Layout (`app/src/main/kotlin/`, default package, entry point `AppKt`)

- `App.kt` - command line, the four commands, buffered UTF-8 stdout
- `Token.kt` - `TokenType` and `Token`
- `Scanner.kt` - source text to tokens
- `Ast.kt` - sealed `Expr` and `Stmt` node classes
- `Parser.kt` - recursive descent parser with panic-mode recovery
- `AstPrinter.kt` - Lisp-style printing for `parse`
- `Resolver.kt` - static scope resolution and resolver errors
- `Interpreter.kt` - evaluation; resolver depths in an `IdentityHashMap`
- `Environment.kt` - scopes
- `LoxObjects.kt` - callables, functions, classes, instances, return signal
- `Reporter.kt` - error output and `RuntimeError`
- `Numbers.kt` - number formatting

## Number formatting

Numbers print three ways. Tokens and parse output use `%.6f` with trailing zeros trimmed (`42.0`),
computed from the exact binary value with `BigDecimal`. `print` uses the shortest round-trip digits
from `Double.toString`, never in exponent form (`1e21` prints as `1000000000000000000000`). The
`evaluate` result uses Go's `%v` style, switching to exponent form when the exponent is below -4 or
at least 6 (`1e+06`, `1e-05`).
