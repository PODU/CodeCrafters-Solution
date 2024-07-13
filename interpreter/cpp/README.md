# Lox interpreter in C++

A tree-walking interpreter for Lox (CodeCrafters "Build your own Interpreter", all stages including
classes and inheritance), ported from the Java reference in `../java`.

## Running

    ./your_program.sh tokenize|parse|evaluate|run <file.lox>

CodeCrafters builds with CMake (C++23; `CMakeLists.txt` globs `src/*.cpp`). The code also builds as C++14,
e.g. `g++ -std=c++14 -O2 -o interpreter src/*.cpp`. Exit codes: 0 ok, 65 syntax/resolve error,
70 runtime error.

## Layout

- `src/main.cpp` - command line, file reading, buffered stdout
- `src/token.*`, `src/scanner.*` - tokens and the scanner
- `src/ast.hpp` - expression and statement nodes (kind tag + static_cast)
- `src/parser.*` - recursive descent parser with panic-mode recovery
- `src/ast_printer.*` - Lisp-style printer for `parse`
- `src/resolver.*` - static scope resolution (depths keyed by node address)
- `src/interpreter.*`, `src/environment.*` - evaluation and scopes
- `src/runtime.*` - functions, classes, instances, `clock`
- `src/value.*` - the `Value` class
- `src/numbers.*` - number formatting
- `src/reporter.*` - error reporting and `RuntimeError`

## Number formatting

Literals (tokenize/parse) use `%.6f` with trailing zeros trimmed (`42.0`). `print` uses the shortest
round-trip digits, found by trying `printf("%.*e", p)` for increasing `p` until `strtod` reads back the
same double, and never uses exponent form. The `evaluate` result uses the same digits in Go `%v` style
(`1e+06`, `1e-05`).
