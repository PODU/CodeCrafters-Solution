# Lox interpreter in Ruby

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

## Layout

| File | What it does |
| --- | --- |
| `app/lox/scanner.rb` | Source text to tokens |
| `app/lox/parser.rb` | Recursive descent parser producing the structs in `app/lox/ast.rb` |
| `app/lox/ast_printer.rb` | The Lisp-style tree printed by `parse` |
| `app/lox/resolver.rb` | Static pass that works out which declaration each variable refers to |
| `app/lox/interpreter.rb` | Walks the tree and runs it |
| `app/lox/runtime.rb` | Environments, functions, classes and instances |
| `app/lox/numbers.rb` | The three number formats |
| `app/main.rb` | The command line |

## Numbers

Tokens and syntax trees always have a decimal point (`42.0`), `print` uses the shortest
plain digits (`42`, `0.30000000000000004`), and the result of `evaluate` uses exponent form
for very large or small values (`1e+06`), matching the CodeCrafters tests.
