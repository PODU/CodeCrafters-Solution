# Lox interpreter in Scala

A tree-walking interpreter for Lox (CodeCrafters "Build your own Interpreter", all stages including
classes and inheritance). It is a port of the Java reference in `../java/`, and aims to match its stdout,
stderr and exit codes exactly. Written in Scala 3 (built with Scala 3.9 by `scala-cli`).

## Running

    ./your_program.sh tokenize|parse|evaluate|run <file.lox>

This builds an assembly jar with `scala-cli package` and runs it with `java -jar`.

Exit codes: 0 ok, 65 for lexical, syntax or resolver errors, 70 for runtime errors.

Local tests (need `scala-cli` on the PATH, see `../tests/run_tests.py`):

    python ../tests/run_tests.py scala

## Layout (`src/main/scala/codecrafters_interpreter/`, package `codecrafters_interpreter`)

- `App.scala` - `object Main` (command line, the four commands, buffered UTF-8 stdout) and `Reporter` (error output)
- `Token.scala` - `TokenType` enum and `Token`
- `Scanner.scala` - source text to tokens
- `Ast.scala` - sealed `Expr` and `Stmt` traits with case class nodes
- `Parser.scala` - recursive descent parser with panic-mode recovery
- `AstPrinter.scala` - Lisp-style printing for `parse`
- `Resolver.scala` - static scope resolution and resolver errors
- `Interpreter.scala` - evaluation; resolver depths in a `java.util.IdentityHashMap`, because case classes
  compare structurally and two identical nodes must stay distinct
- `Environment.scala` - scopes
- `Runtime.scala` - callables, functions, classes, instances, `RuntimeError` and the return signal
- `Numbers.scala` - number formatting

## Number formatting

Numbers print three ways. Tokens and parse output use `%.6f` with trailing zeros trimmed (`42.0`),
computed from the exact binary value with `java.math.BigDecimal` and `HALF_EVEN` rounding. `print` uses
the shortest round-trip digits from `java.lang.Double.toString` (shortest since JDK 19), never in exponent
form (`1e21` prints as `1000000000000000000000`). The `evaluate` result uses Go's `%v` style, switching to
exponent form when the exponent is below -4 or at least 6 (`1e+06`, `1e-05`).
