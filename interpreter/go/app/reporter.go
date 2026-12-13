package main

import (
	"fmt"
	"os"
)

// Reporter prints compile and runtime errors in the expected format and remembers whether there were any.
type Reporter struct {
	HadError bool
}

func (r *Reporter) ErrorAtLine(line int, message string) {
	r.report(line, "", message)
}

func (r *Reporter) ErrorAt(token *Token, message string) {
	if token.Type == EOF {
		r.report(token.Line, " at end", message)
	} else {
		r.report(token.Line, " at '"+token.Lexeme+"'", message)
	}
}

func (r *Reporter) RuntimeError(err *RuntimeError) {
	fmt.Fprintf(os.Stderr, "%s\n[line %d]\n", err.Message, err.Token.Line)
}

func (r *Reporter) report(line int, where, message string) {
	fmt.Fprintf(os.Stderr, "[line %d] Error%s: %s\n", line, where, message)
	r.HadError = true
}

// RuntimeError is an error while the program runs; the token gives the line number.
type RuntimeError struct {
	Token   *Token
	Message string
}
