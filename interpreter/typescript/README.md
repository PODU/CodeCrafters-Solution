# Lox interpreter in TypeScript

A tree-walking interpreter for Lox (from *Crafting Interpreters*), covering all stages of the
CodeCrafters "Build your own Interpreter" challenge: scanning, parsing, evaluation, statements,
control flow, functions, closures, the resolver, classes and inheritance.

## Running

```sh
./your_program.sh tokenize|parse|evaluate|run <file.lox>
```

CodeCrafters runs it with `bun run app/main.ts`. Locally it also runs on Node 22 with
`node --experimental-strip-types app/main.ts ...`, so the code uses only erasable TypeScript
syntax (no enums, namespaces or parameter properties) and imports local modules with `.ts` extensions.

Exit codes: 0 ok, 65 syntax or resolver error, 70 runtime error.

## Layout

| File | What it does |
| --- | --- |
| `app/main.ts` | CLI entry: the four commands, exit codes |
| `app/token.ts` | Token types (string literal union) and the token shape |
| `app/scanner.ts` | Source text to tokens, reporting lexical errors |
| `app/ast.ts` | Expression and statement nodes (discriminated unions) |
| `app/parser.ts` | Recursive descent parser with panic-mode recovery |
| `app/astPrinter.ts` | Lisp-style printer for the `parse` command |
| `app/resolver.ts` | Static pass: scope depths and static errors |
| `app/interpreter.ts` | Evaluates the tree |
| `app/environment.ts` | Variable scopes |
| `app/values.ts` | Runtime values: functions, classes, instances, natives |
| `app/numbers.ts` | The three number formats |
| `app/reporter.ts`, `app/runtimeError.ts` | Error reporting |
| `app/output.ts` | Buffered stdout written with `fs.writeSync` |

## Number formatting

Numbers print three ways:

- **Tokens and syntax trees**: like C `printf("%.6f")` with trailing zeros trimmed (`42.0`, `1234.123457`).
  This is computed exactly with BigInt from the double's bits, because `toFixed` rounds ties
  differently and switches to exponent form from 1e21 up.
- **`print`**: shortest round-trip digits (from `toExponential()`), never in exponent form
  (`1e21` prints as `1000000000000000000000`).
- **`evaluate` result**: Go's `%v` style, with exponent form when the exponent is below -4 or at least 6 (`1e+06`).

`NaN` and infinities print as `NaN`, `+Inf` and `-Inf`.
