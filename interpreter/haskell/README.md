# Lox interpreter in Haskell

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

Local test corpus: `python ../tests/run_tests.py haskell` (needs `stack`).

`package.yaml` and `stack.yaml` are unchanged from the starter. hpack picks up the
modules under `app/` automatically. Only `base`, `containers`, `mtl`, `text`,
`bytestring` and `time` from the listed dependencies are used.

## Layout (`app/`)

- `Main.hs` - CLI, the four commands, UTF-8 I/O, buffered stdout and exit codes
- `Lox/Token.hs` - token types, the token record, compile-error message formats
- `Lox/Scanner.hs` - source text to tokens
- `Lox/Ast.hs` - expression and statement nodes (Variable/Assign/This/Super carry unique ids)
- `Lox/Parser.hs` - recursive descent parser (a small state + abort monad) with panic-mode recovery
- `Lox/AstPrinter.hs` - Lisp-style printer for `parse`
- `Lox/Resolver.hs` - static scope resolution (`State`), node id -> depth in an `IntMap`
- `Lox/Value.hs` - runtime values, IORef-based environments, functions/classes/instances
- `Lox/Interpreter.hs` - evaluator; runtime errors and returns are IO exceptions
- `Lox/Numbers.hs` - number formatting

## Number formatting

Lox numbers are `Double`, printed three ways:

- tokenize/parse literals: like `printf("%.6f")`, computed exactly with `toRational` and
  `round` (half-to-even), trailing zeros trimmed, at least one decimal (`42.0`)
- `print`: shortest round-trip digits (`Numeric.floatToDigits 10`), never in exponent
  form (`1e21` prints as `1000000000000000000000`)
- `evaluate` result: Go `%v` style, exponent form when the exponent is < -4 or >= 6
  (`1e+06`, `1e-05`)

NaN prints as `NaN`, infinities as `+Inf` / `-Inf`, negative zero as `-0`.
