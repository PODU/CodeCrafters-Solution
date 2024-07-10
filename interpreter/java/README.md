# A Lox interpreter in Java

My take on the [CodeCrafters "Build your own Interpreter"](https://app.codecrafters.io/courses/interpreter/overview)
challenge, including all of its extensions. It's a tree-walking interpreter for Lox,
the language from Robert Nystrom's [Crafting Interpreters](https://craftinginterpreters.com/).

Lox has:

- numbers, strings, booleans and `nil`
- arithmetic, comparison and logic operators
- variables with block scope
- `if`, `while` and `for`
- functions with closures
- classes with fields, methods, initializers and inheritance (`super`)

```lox
class Counter {
  init() { this.count = 0; }
  tick() { this.count = this.count + 1; return this.count; }
}

var counter = Counter();
counter.tick();
print counter.tick(); // 2
```

## Running it

You'll need Java 25 and Maven. Each command shows a different stage of the pipeline:

```sh
./your_program.sh tokenize file.lox   # the tokens
./your_program.sh parse file.lox      # the syntax tree for one expression
./your_program.sh evaluate file.lox   # the value of one expression
./your_program.sh run file.lox        # runs a whole program
```

Exit codes follow the book:

| Code | Meaning |
| --- | --- |
| 65 | The source has a syntax or scoping error |
| 70 | The program hit an error while running |

## How it fits together

The pipeline runs in this order:

| Step | File | What it does |
| --- | --- | --- |
| 1 | `Scanner` | Turns source text into tokens |
| 2 | `Parser` | Recursive descent, producing `Expr` and `Stmt` nodes |
| 3 | `Resolver` | Static pass that works out which declaration each variable refers to |
| 4 | `Interpreter` | Walks the tree and runs it |

The syntax tree uses records and sealed interfaces, so the resolver and interpreter
are plain pattern-matching `switch`es. The compiler checks that every kind of node is
handled. The book uses the visitor pattern instead.

The resolver records how many scopes out each variable lives. A closure then keeps
seeing the variable it captured, even after a newer variable with the same name
shows up. The resolver also catches mistakes like `return` outside a function, or a
class inheriting from itself.

## Matching the tests

Numbers print differently depending on where they appear. `Numbers.java` handles
all three cases so they match the reference implementation that CodeCrafters tests
against:

| Where | Format | Examples |
| --- | --- | --- |
| Tokens and syntax trees | Always a decimal point | `42.0`, `1.23` |
| `print` | Plain digits | `42`, `0.30000000000000004` |
| Result of `evaluate` | Exponent form for very large or very small numbers | `1e+06` |
