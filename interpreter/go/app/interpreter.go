package main

import (
	"bufio"
	"fmt"
	"strconv"
)

// Interpreter walks the syntax tree and runs it. Runtime errors unwind as a *RuntimeError panic.
type Interpreter struct {
	globals     *Environment
	environment *Environment
	out         *bufio.Writer
	// Keyed by node identity (pointer), so two textually identical expressions stay distinct.
	locals map[Expr]int
}

func NewInterpreter(out *bufio.Writer) *Interpreter {
	globals := NewEnvironment(nil)
	globals.Define("clock", clockNative())
	return &Interpreter{globals: globals, environment: globals, out: out, locals: map[Expr]int{}}
}

// Execute runs a program. A runtime error is returned rather than panicking out.
func (in *Interpreter) Execute(program []Stmt) (err *RuntimeError) {
	defer catchRuntimeError(&err)
	for _, stmt := range program {
		in.execute(stmt)
	}
	return nil
}

func (in *Interpreter) Evaluate(expr Expr) (value any, err *RuntimeError) {
	defer catchRuntimeError(&err)
	return in.evaluate(expr), nil
}

func catchRuntimeError(err **RuntimeError) {
	if r := recover(); r != nil {
		rte, ok := r.(*RuntimeError)
		if !ok {
			panic(r)
		}
		*err = rte
	}
}

// resolve is called by the resolver for every variable that isn't a global.
func (in *Interpreter) resolve(expr Expr, depth int) {
	in.locals[expr] = depth
}

// execute runs one statement. returned is true when a return statement ran, with its value.
func (in *Interpreter) execute(stmt Stmt) (value any, returned bool) {
	switch s := stmt.(type) {
	case *ExpressionStmt:
		in.evaluate(s.Expression)
	case *PrintStmt:
		in.out.WriteString(stringify(in.evaluate(s.Expression)))
		in.out.WriteByte('\n')
	case *VarStmt:
		var v any
		if s.Initializer != nil {
			v = in.evaluate(s.Initializer)
		}
		in.environment.Define(s.Name.Lexeme, v)
	case *BlockStmt:
		return in.executeBlock(s.Statements, NewEnvironment(in.environment))
	case *IfStmt:
		if isTruthy(in.evaluate(s.Condition)) {
			return in.execute(s.ThenBranch)
		} else if s.ElseBranch != nil {
			return in.execute(s.ElseBranch)
		}
	case *WhileStmt:
		for isTruthy(in.evaluate(s.Condition)) {
			if v, ret := in.execute(s.Body); ret {
				return v, true
			}
		}
	case *FunctionStmt:
		in.environment.Define(s.Name.Lexeme, &LoxFunction{declaration: s, closure: in.environment})
	case *ReturnStmt:
		var v any
		if s.Value != nil {
			v = in.evaluate(s.Value)
		}
		return v, true
	case *ClassStmt:
		in.defineClass(s)
	}
	return nil, false
}

func (in *Interpreter) executeBlock(statements []Stmt, scope *Environment) (value any, returned bool) {
	previous := in.environment
	defer func() { in.environment = previous }() // also on runtime errors, which unwind through here
	in.environment = scope
	for _, stmt := range statements {
		if v, ret := in.execute(stmt); ret {
			return v, true
		}
	}
	return nil, false
}

func (in *Interpreter) defineClass(s *ClassStmt) {
	var superclass *LoxClass
	if s.Superclass != nil {
		class, ok := in.evaluate(s.Superclass).(*LoxClass)
		if !ok {
			panic(&RuntimeError{Token: s.Superclass.Name, Message: "Superclass must be a class."})
		}
		superclass = class
	}

	in.environment.Define(s.Name.Lexeme, nil)
	if superclass != nil {
		// Matches the extra scope the resolver made, so "super" sits where it expects.
		in.environment = NewEnvironment(in.environment)
		in.environment.Define("super", superclass)
	}

	methods := map[string]*LoxFunction{}
	for _, method := range s.Methods {
		methods[method.Name.Lexeme] = &LoxFunction{
			declaration:   method,
			closure:       in.environment,
			isInitializer: method.Name.Lexeme == "init",
		}
	}
	class := &LoxClass{name: s.Name.Lexeme, superclass: superclass, methods: methods}

	if superclass != nil {
		in.environment = in.environment.enclosing
	}
	in.environment.Assign(s.Name, class)
}

func (in *Interpreter) evaluate(expr Expr) any {
	switch e := expr.(type) {
	case *LiteralExpr:
		return e.Value
	case *GroupingExpr:
		return in.evaluate(e.Expression)
	case *UnaryExpr:
		return in.unary(e)
	case *BinaryExpr:
		return in.binary(e)
	case *LogicalExpr:
		// Short-circuits, and hands back the operand itself rather than true or false.
		left := in.evaluate(e.Left)
		if (e.Operator.Type == OR) == isTruthy(left) {
			return left
		}
		return in.evaluate(e.Right)
	case *VariableExpr:
		return in.lookUp(e.Name, expr)
	case *AssignExpr:
		value := in.evaluate(e.Value)
		if depth, ok := in.locals[expr]; ok {
			in.environment.AssignAt(depth, e.Name, value)
		} else {
			in.globals.Assign(e.Name, value)
		}
		return value
	case *CallExpr:
		return in.call(e)
	case *GetExpr:
		if instance, ok := in.evaluate(e.Object).(*LoxInstance); ok {
			return instance.Get(e.Name)
		}
		panic(&RuntimeError{Token: e.Name, Message: "Only instances have properties."})
	case *SetExpr:
		instance, ok := in.evaluate(e.Object).(*LoxInstance)
		if !ok {
			panic(&RuntimeError{Token: e.Name, Message: "Only instances have fields."})
		}
		value := in.evaluate(e.Value)
		instance.Set(e.Name, value)
		return value
	case *ThisExpr:
		return in.lookUp(e.Keyword, expr)
	case *SuperExpr:
		return in.superMethod(e)
	}
	panic("unknown expression")
}

func (in *Interpreter) unary(e *UnaryExpr) any {
	right := in.evaluate(e.Right)
	if e.Operator.Type == BANG {
		return !isTruthy(right)
	}
	return -number(e.Operator, right, "Operand must be a number.")
}

func (in *Interpreter) binary(e *BinaryExpr) any {
	left := in.evaluate(e.Left)
	right := in.evaluate(e.Right)
	op := e.Operator

	switch op.Type {
	case PLUS:
		if a, ok := left.(float64); ok {
			if b, ok := right.(float64); ok {
				return a + b
			}
		}
		if a, ok := left.(string); ok {
			if b, ok := right.(string); ok {
				return a + b
			}
		}
		panic(&RuntimeError{Token: op, Message: "Operands must be two numbers or two strings."})
	case EQUAL_EQUAL:
		return isEqual(left, right)
	case BANG_EQUAL:
		return !isEqual(left, right)
	}

	a := number(op, left, "Operands must be numbers.")
	b := number(op, right, "Operands must be numbers.")
	switch op.Type {
	case MINUS:
		return a - b
	case STAR:
		return a * b
	case SLASH:
		return a / b // dividing by zero gives infinity, as with any double
	case GREATER:
		return a > b
	case GREATER_EQUAL:
		return a >= b
	case LESS:
		return a < b
	case LESS_EQUAL:
		return a <= b
	}
	panic("unexpected binary operator " + op.Lexeme)
}

func (in *Interpreter) call(e *CallExpr) any {
	callee := in.evaluate(e.Callee)
	arguments := make([]any, 0, len(e.Arguments))
	for _, arg := range e.Arguments {
		arguments = append(arguments, in.evaluate(arg))
	}

	function, ok := callee.(Callable)
	if !ok {
		panic(&RuntimeError{Token: e.Paren, Message: "Can only call functions and classes."})
	}
	if len(arguments) != function.Arity() {
		panic(&RuntimeError{Token: e.Paren, Message: fmt.Sprintf(
			"Expected %d arguments but got %d.", function.Arity(), len(arguments))})
	}
	return function.Call(in, arguments)
}

func (in *Interpreter) superMethod(e *SuperExpr) any {
	depth := in.locals[e]
	superclass := in.environment.GetAt(depth, "super").(*LoxClass)
	// "this" always lives one scope inside the scope that holds "super".
	instance := in.environment.GetAt(depth-1, "this").(*LoxInstance)
	method := superclass.FindMethod(e.Method.Lexeme)
	if method == nil {
		panic(&RuntimeError{Token: e.Method, Message: "Undefined property '" + e.Method.Lexeme + "'."})
	}
	return method.Bind(instance)
}

func (in *Interpreter) lookUp(name *Token, expr Expr) any {
	if depth, ok := in.locals[expr]; ok {
		return in.environment.GetAt(depth, name.Lexeme)
	}
	return in.globals.Get(name)
}

// isTruthy: only false and nil are falsey. Everything else, including 0 and "", is true.
func isTruthy(value any) bool {
	switch v := value.(type) {
	case nil:
		return false
	case bool:
		return v
	}
	return true
}

// isEqual relies on Go's interface equality: different dynamic types are never equal, numbers
// compare as IEEE doubles (-0 == 0, NaN != NaN), strings by content, and objects by pointer identity.
func isEqual(a, b any) bool {
	return a == b
}

func number(op *Token, operand any, message string) float64 {
	if v, ok := operand.(float64); ok {
		return v
	}
	panic(&RuntimeError{Token: op, Message: message})
}

func stringify(value any) string {
	switch v := value.(type) {
	case nil:
		return "nil"
	case bool:
		return strconv.FormatBool(v)
	case float64:
		return plainNumber(v)
	case string:
		return v
	case fmt.Stringer:
		return v.String()
	}
	return fmt.Sprint(value)
}
