# Lox interpreter (JavaScript)

A tree-walking interpreter for Lox, for the CodeCrafters "Build your own Interpreter" challenge
(all stages, including classes and inheritance). Ported from the Java reference port.

## Running

```sh
./your_program.sh tokenize|parse|evaluate|run <file.lox>
```

Needs Node.js (developed on Node 22; CodeCrafters runs nodejs-25). No dependencies, no build step.
Exit codes: 0 ok, 65 lexical/syntax/resolver error, 70 runtime error.

## Layout

All sources are ES modules in `app/`:

| File | Contents |
| --- | --- |
| `main.js` | CLI entry: the four commands and exit codes |
| `token.js` | `Token` and the keyword table |
| `scanner.js` | Source text to tokens |
| `ast.js` | Expression and statement node classes (visitor `accept`) |
| `parser.js` | Recursive descent parser with panic-mode recovery |
| `astPrinter.js` | Lisp-style printer for the `parse` command |
| `resolver.js` | Static pass: scope depths and resolver errors |
| `interpreter.js` | Evaluates the tree; `stringify` for printed values |
| `environment.js` | Variable scopes |
| `runtime.js` | Functions, classes, instances, the `clock` native |
| `errors.js` | `RuntimeError` and the return signal |
| `reporter.js` | Error message formatting |
| `numbers.js` | The three number formats |
| `output.js` | Buffered stdout written with `fs.writeSync` |

Stdout is buffered and written with `fs.writeSync` before `process.exit`, so piped output is never cut off.

## Number formatting

- tokenize/parse: like C `printf("%.6f")`, trailing zeros trimmed (`42.0`). This uses BigInt on the
  exact binary value of the double. `toFixed` would round exact ties away from zero and switch to
  exponent form at 1e21.
- print: the shortest round-trip digits from `String(n)`, never in exponent form (`1e21` prints as
  `1000000000000000000000`).
- evaluate result: the same digits in Go `%v` style (`1e+06`, `1e-05`).
