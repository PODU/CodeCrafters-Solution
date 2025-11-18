# Lox interpreter in PHP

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
| `app/Lox/Scanner.php` | Source text to tokens |
| `app/Lox/Parser.php` | Recursive descent parser producing the classes in `app/Lox/Ast.php` |
| `app/Lox/AstPrinter.php` | The Lisp-style tree printed by `parse` |
| `app/Lox/Resolver.php` | Static pass that works out which declaration each variable refers to |
| `app/Lox/Interpreter.php` | Walks the tree and runs it |
| `app/Lox/Runtime.php` | Environments, functions, classes and instances |
| `app/Lox/Numbers.php` | The three number formats |
| `app/Lox/Token.php` | Tokens, error reporting and the output buffer |
| `app/main.php` | The command line |

## Numbers

Tokens and syntax trees always have a decimal point (`42.0`), `print` uses the shortest
plain digits (`42`, `0.30000000000000004`), and the result of `evaluate` uses exponent form
for very large or small values (`1e+06`), matching the CodeCrafters tests.
