import sys

from . import ast_printer, numbers
from .interpreter import Interpreter, stringify
from .parser import Parser
from .reporter import LoxRuntimeError, Reporter
from .resolver import Resolver
from .scanner import Scanner

# Same exit codes as the book's jlox, which got them from sysexits.h.
SYNTAX_ERROR = 65
RUNTIME_ERROR = 70


def tokenize(source: str, out: list[str]) -> int:
    reporter = Reporter()
    for token in Scanner(source, reporter).scan_tokens():
        if isinstance(token.literal, float):
            literal = numbers.literal(token.literal)
        else:
            literal = "null" if token.literal is None else token.literal
        out.append("%s %s %s" % (token.type.name, token.lexeme, literal))
    return SYNTAX_ERROR if reporter.had_error else 0


def parse(source: str, out: list[str]) -> int:
    reporter = Reporter()
    expression = Parser(Scanner(source, reporter).scan_tokens(), reporter).parse_expression()
    if reporter.had_error:
        return SYNTAX_ERROR
    out.append(ast_printer.print_expr(expression))
    return 0


def evaluate(source: str, out: list[str]) -> int:
    reporter = Reporter()
    expression = Parser(Scanner(source, reporter).scan_tokens(), reporter).parse_expression()
    if reporter.had_error:
        return SYNTAX_ERROR
    try:
        value = Interpreter(out).evaluate(expression)
    except LoxRuntimeError as error:
        Reporter.runtime_error(error)
        return RUNTIME_ERROR
    out.append(numbers.compact(value) if isinstance(value, float) else stringify(value))
    return 0


def run(source: str, out: list[str]) -> int:
    reporter = Reporter()
    program = Parser(Scanner(source, reporter).scan_tokens(), reporter).parse_program()
    if reporter.had_error:
        return SYNTAX_ERROR
    interpreter = Interpreter(out)
    Resolver(interpreter, reporter).resolve(program)
    if reporter.had_error:
        return SYNTAX_ERROR
    try:
        interpreter.execute_all(program)
    except LoxRuntimeError as error:
        Reporter.runtime_error(error)
        return RUNTIME_ERROR
    return 0


COMMANDS = {"tokenize": tokenize, "parse": parse, "evaluate": evaluate, "run": run}


def main():
    # Always UTF-8 and "\n", whatever the platform's defaults are.
    sys.stdout.reconfigure(encoding="utf-8", newline="\n")
    sys.stderr.reconfigure(encoding="utf-8", newline="\n")
    sys.setrecursionlimit(20000)

    if len(sys.argv) < 3:
        print("Usage: ./your_program.sh tokenize|parse|evaluate|run <filename>", file=sys.stderr)
        sys.exit(1)
    command, filename = sys.argv[1], sys.argv[2]
    if command not in COMMANDS:
        print("Unknown command: " + command, file=sys.stderr)
        sys.exit(1)
    try:
        with open(filename, encoding="utf-8", newline="") as file:
            source = file.read()
    except OSError as error:
        print("Error reading file: %s" % error, file=sys.stderr)
        sys.exit(1)

    out: list[str] = []
    try:
        code = COMMANDS[command](source, out)
    finally:
        # Whatever the program printed before failing still belongs on stdout.
        if out:
            sys.stdout.write("\n".join(out) + "\n")
        sys.stdout.flush()
    sys.exit(code)


if __name__ == "__main__":
    main()
