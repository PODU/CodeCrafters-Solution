# Lox interpreter in Elixir

A tree-walking interpreter for Lox, the language from
[Crafting Interpreters](https://craftinginterpreters.com/), written for the CodeCrafters
["Build your own Interpreter"](https://app.codecrafters.io/courses/interpreter/overview) challenge.
It covers every stage: scanning, parsing, evaluating, statements, control flow, functions,
closures, the resolver, classes and inheritance.

## Running it

```sh
./your_program.sh tokenize file.lox   # the tokens
./your_program.sh parse file.lox      # the syntax tree of one expression
./your_program.sh evaluate file.lox   # the value of one expression
./your_program.sh run file.lox        # runs a whole program
```

The script builds an escript with `mix escript.build` (Elixir 1.19). Exit code 65 means a
syntax or scoping error, 70 a runtime error.

## Layout

| File | What it does |
| --- | --- |
| `lib/main.ex` | The command line (`CLI.main/1`, the escript entry point) |
| `lib/lox/token.ex` | The token struct |
| `lib/lox/scanner.ex` | Source text to tokens |
| `lib/lox/ast.ex` | Syntax tree structs (`Lox.Expr.*`, `Lox.Stmt.*`) |
| `lib/lox/parser.ex` | Recursive descent parser |
| `lib/lox/ast_printer.ex` | The Lisp-style tree printed by `parse` |
| `lib/lox/resolver.ex` | Static pass that works out which declaration each variable refers to |
| `lib/lox/interpreter.ex` | Walks the tree and runs it |
| `lib/lox/environment.ex` | Scopes, stored in the process dictionary under a reference |
| `lib/lox/runtime.ex` | Function, class and instance structs, runtime errors |
| `lib/lox/numbers.ex` | Number arithmetic and the three number formats |
| `lib/lox/reporter.ex` | Error messages |
| `lib/lox/output.ex` | Buffered stdout |

Environments and instance fields are mutable state, so they live in the process
dictionary, keyed by `make_ref()`. Nodes the resolver annotates carry a unique id, and
their scope depth is stored under that id.

## Numbers

Numbers print differently depending on where they appear, to match the CodeCrafters tests:
tokens and syntax trees always have a decimal point (`42.0`, computed exactly with integer
arithmetic), `print` uses the shortest plain digits (`42`, `0.30000000000000004`, from
`:erlang.float_to_binary(f, [:short])`), and the result of `evaluate` switches to exponent
form for very large or small values (`1e+06`).

BEAM floats can't hold infinity or NaN (the operation raises instead), so those are the
atoms `:inf`, `:neg_inf` and `:nan`, and `Lox.Numbers` does IEEE arithmetic and comparisons
with them (`1/0` prints `+Inf`, `0/0` prints `NaN`, overflow gives an infinity). Negative
zero is a real `-0.0`, detected from its sign bit.
