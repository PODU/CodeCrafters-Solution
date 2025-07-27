# Lox interpreter in Python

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

Exit code 65 means a syntax or scoping error, 70 a runtime error.
Needs Python 3.12 or newer (CodeCrafters uses 3.14 via `uv`).

## Layout

| File | What it does |
| --- | --- |
| `app/scanner.py` | Source text to tokens |
| `app/parser.py` | Recursive descent parser producing the nodes in `app/ast.py` |
| `app/ast_printer.py` | The Lisp-style tree printed by `parse` |
| `app/resolver.py` | Static pass that works out which declaration each variable refers to |
| `app/interpreter.py` | Walks the tree and runs it (pattern matching on the nodes) |
| `app/runtime.py` | Environments, functions, classes and instances |
| `app/numbers.py` | The three number formats |
| `app/main.py` | The command line |

## Numbers

Numbers print differently depending on where they appear, to match the CodeCrafters tests:
tokens and syntax trees always have a decimal point (`42.0`), `print` uses the shortest
plain digits (`42`, `0.30000000000000004`), and the result of `evaluate` switches to exponent
form for very large or small values (`1e+06`).
