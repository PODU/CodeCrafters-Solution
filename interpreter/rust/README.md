# Lox interpreter in Rust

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

Local test corpus: `python ../tests/run_tests.py rust`.

No external crates are used; `Cargo.toml` and `Cargo.lock` are unchanged from the starter.

## Layout (`src/`)

- `main.rs` - CLI, the four commands, buffered stdout and exit codes (runs on a big-stack thread)
- `token.rs` - token types and the token struct
- `scanner.rs` - source text to tokens
- `ast.rs` - expression and statement nodes; variable-like nodes carry a unique id
- `parser.rs` - recursive descent parser with panic-mode recovery
- `ast_printer.rs` - Lisp-style printer for `parse`
- `resolver.rs` - static scope resolution and static errors (depths keyed by node id)
- `interpreter.rs` - evaluator, runtime errors, `Result`-based return/error unwinding
- `environment.rs` - scopes as `Rc<RefCell<Environment>>`
- `value.rs` - `Value` enum, functions, native `clock`, classes, instances
- `numbers.rs` - number formatting
- `reporter.rs` - error reporting

## Number formatting

Lox numbers are f64, printed three ways:

- tokenize/parse literals: `{:.6}` (exact, ties to even, like `%.6f`), trailing zeros trimmed,
  at least one decimal (`42.0`)
- `print`: shortest round-trip digits (from `{:e}`), never in exponent form
  (`1e21` prints as `1000000000000000000000`)
- `evaluate` result: Go's `%v` style, exponent form when the exponent is below -4 or at least 6
  (`1e+06`)
