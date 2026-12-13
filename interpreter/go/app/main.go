package main

import (
	"bufio"
	"fmt"
	"os"
)

// Same exit codes as the book's jlox, which got them from sysexits.h.
const (
	syntaxError  = 65
	runtimeError = 70
)

func main() {
	if len(os.Args) < 3 {
		fmt.Fprintln(os.Stderr, "Usage: ./your_program.sh tokenize|parse|evaluate|run <filename>")
		os.Exit(1)
	}

	command, filename := os.Args[1], os.Args[2]
	contents, err := os.ReadFile(filename)
	if err != nil {
		fmt.Fprintf(os.Stderr, "Error reading file: %v\n", err)
		os.Exit(1)
	}
	source := string(contents)

	out := bufio.NewWriter(os.Stdout)
	var code int
	switch command {
	case "tokenize":
		code = tokenize(source, out)
	case "parse":
		code = parse(source, out)
	case "evaluate":
		code = evaluate(source, out)
	case "run":
		code = run(source, out)
	default:
		fmt.Fprintf(os.Stderr, "Unknown command: %s\n", command)
		code = 1
	}
	out.Flush()
	os.Exit(code)
}

func tokenize(source string, out *bufio.Writer) int {
	reporter := &Reporter{}
	for _, token := range NewScanner(source, reporter).ScanTokens() {
		fmt.Fprintf(out, "%s %s %s\n", token.Type, token.Lexeme, describeLiteral(token.Literal))
	}
	if reporter.HadError {
		return syntaxError
	}
	return 0
}

func parse(source string, out *bufio.Writer) int {
	reporter := &Reporter{}
	expr := NewParser(NewScanner(source, reporter).ScanTokens(), reporter).ParseExpression()
	if reporter.HadError {
		return syntaxError
	}
	fmt.Fprintln(out, printAst(expr))
	return 0
}

func evaluate(source string, out *bufio.Writer) int {
	reporter := &Reporter{}
	expr := NewParser(NewScanner(source, reporter).ScanTokens(), reporter).ParseExpression()
	if reporter.HadError {
		return syntaxError
	}
	value, err := NewInterpreter(out).Evaluate(expr)
	if err != nil {
		reporter.RuntimeError(err)
		return runtimeError
	}
	if number, ok := value.(float64); ok {
		fmt.Fprintln(out, compactNumber(number))
	} else {
		fmt.Fprintln(out, stringify(value))
	}
	return 0
}

func run(source string, out *bufio.Writer) int {
	reporter := &Reporter{}
	program := NewParser(NewScanner(source, reporter).ScanTokens(), reporter).ParseProgram()
	if reporter.HadError {
		return syntaxError
	}

	interpreter := NewInterpreter(out)
	NewResolver(interpreter, reporter).Resolve(program)
	if reporter.HadError {
		return syntaxError
	}

	if err := interpreter.Execute(program); err != nil {
		out.Flush() // whatever the program printed before failing still belongs on screen first
		reporter.RuntimeError(err)
		return runtimeError
	}
	return 0
}
