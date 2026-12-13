package main

import "strings"

// printAst prints an expression in Lisp style, like (* (- 1.0) (group 2.0)), for the parse command.
func printAst(expr Expr) string {
	switch e := expr.(type) {
	case *BinaryExpr:
		return wrap(e.Operator.Lexeme, e.Left, e.Right)
	case *LogicalExpr:
		return wrap(e.Operator.Lexeme, e.Left, e.Right)
	case *GroupingExpr:
		return wrap("group", e.Expression)
	case *UnaryExpr:
		return wrap(e.Operator.Lexeme, e.Right)
	case *LiteralExpr:
		switch v := e.Value.(type) {
		case nil:
			return "nil"
		case float64:
			return literalNumber(v)
		case bool:
			if v {
				return "true"
			}
			return "false"
		case string:
			return v
		}
	case *VariableExpr:
		return e.Name.Lexeme
	case *AssignExpr:
		return wrap("= "+e.Name.Lexeme, e.Value)
	case *CallExpr:
		return wrap("call "+printAst(e.Callee), e.Arguments...)
	case *GetExpr:
		return "(. " + printAst(e.Object) + " " + e.Name.Lexeme + ")"
	case *SetExpr:
		return "(= " + printAst(e.Object) + " " + e.Name.Lexeme + " " + printAst(e.Value) + ")"
	case *ThisExpr:
		return "this"
	case *SuperExpr:
		return "(super " + e.Method.Lexeme + ")"
	}
	panic("unknown expression")
}

func wrap(name string, parts ...Expr) string {
	var b strings.Builder
	b.WriteByte('(')
	b.WriteString(name)
	for _, part := range parts {
		b.WriteByte(' ')
		b.WriteString(printAst(part))
	}
	b.WriteByte(')')
	return b.String()
}
