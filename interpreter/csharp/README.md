# Lox interpreter in C#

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
Needs the .NET 9 SDK (`dotnet build`).

## Layout

| File | What it does |
| --- | --- |
| `src/main.cs` | The command line (top-level statements) |
| `src/Token.cs` | Token types and the `Token` record |
| `src/Scanner.cs` | Source text to tokens |
| `src/Ast.cs` | Expression and statement nodes, as records |
| `src/Parser.cs` | Recursive descent parser |
| `src/AstPrinter.cs` | The Lisp-style tree printed by `parse` |
| `src/Resolver.cs` | Static pass that works out which declaration each variable refers to |
| `src/Interpreter.cs` | Walks the tree and runs it (pattern matching on the nodes) |
| `src/Environment.cs` | `LoxEnvironment`, one scope of variables |
| `src/Runtime.cs` | Functions, classes, instances and the runtime error type |
| `src/Reporter.cs` | Error messages and exit codes |
| `src/Numbers.cs` | The three number formats |

## Numbers

Numbers print differently depending on where they appear, to match the CodeCrafters tests:
tokens and syntax trees always have a decimal point (`42.0`, rounded to six decimals like C's
`%.6f`, computed exactly with `BigInteger`), `print` uses the shortest plain digits (`42`,
`0.30000000000000004`, taken from `double.ToString("R")`), and the result of `evaluate` switches
to exponent form for very large or small values (`1e+06`). All formatting uses
`CultureInfo.InvariantCulture`.
