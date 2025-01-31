# Lox interpreter in C

A tree-walking interpreter for [Lox](https://craftinginterpreters.com/the-lox-language.html),
written for the CodeCrafters ["Build your own Interpreter"](https://app.codecrafters.io/courses/interpreter/overview)
challenge. It covers all stages: scanning, parsing, evaluation, statements, control flow,
functions, closures, resolving, classes and inheritance. It is a port of the Java reference port
and behaves the same way (stdout, stderr and exit codes).

## Running

```sh
./your_program.sh tokenize|parse|evaluate|run <file.lox>
```

The program builds with CMake (C23, as on CodeCrafters). The code is also valid C11. To build by hand:

```sh
gcc -std=c11 -O2 -o interpreter src/*.c -lm
```

On MinGW, add `-D__USE_MINGW_ANSI_STDIO=1` so `printf` rounds correctly.

Exit codes: 0 for success, 65 for lexical, syntax or resolver errors, 70 for runtime errors.

## Layout

| File | Purpose |
| --- | --- |
| `src/main.c` | CLI: reads the file in binary mode and dispatches the four commands |
| `src/common.[ch]` | allocation helpers, string interning, `LIST_PUSH`, `StrBuf` |
| `src/token.h`, `src/scanner.[ch]` | tokens and the scanner |
| `src/ast.[ch]` | expression and statement nodes, and the parse-command printer |
| `src/parser.[ch]` | recursive-descent parser, with panic-mode recovery done through `setjmp`/`longjmp` |
| `src/resolver.[ch]` | static scope resolution; it stores each depth in the node itself |
| `src/interpreter.[ch]` | the tree walker |
| `src/environment.[ch]` | scopes, each a hash map of variables |
| `src/value.[ch]`, `src/object.[ch]` | tagged-union values, plus strings, functions, classes and instances |
| `src/table.[ch]` | hash map keyed by interned names |
| `src/numbers.[ch]` | the three number formats |
| `src/reporter.[ch]` | compile-error and runtime-error reporting |

## Number formatting

- tokenize and parse use `printf("%.6f")` with trailing zeros removed, keeping one digit after the point (`42.0`).
- print uses the shortest digits that round-trip, and never uses exponent form (`1e21` prints as `1000000000000000000000`).
- The evaluate result is printed like Go's `%v`: `1e+06`, `1e-05`.

To find the shortest digits, the program tries `printf("%.*e", p)` for p = 0..16 and stops at the first
output that `strtod` reads back as the same double.

## Notes

Memory is never freed; the interpreter exits as soon as the program finishes. Deep recursion is
limited by the C stack: on Windows' default 1 MB stack, a Lox call depth of about 2000 works.
