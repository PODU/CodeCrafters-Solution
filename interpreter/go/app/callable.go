package main

import "time"

// Callable is anything that can go before (...): functions, classes, and native functions like clock.
type Callable interface {
	Arity() int
	Call(interpreter *Interpreter, arguments []any) any
}

type NativeFunction struct {
	arity int
	fn    func(arguments []any) any
}

func (n *NativeFunction) Arity() int { return n.arity }

func (n *NativeFunction) Call(_ *Interpreter, arguments []any) any { return n.fn(arguments) }

func (n *NativeFunction) String() string { return "<native fn>" }

func clockNative() *NativeFunction {
	return &NativeFunction{arity: 0, fn: func([]any) any {
		return float64(time.Now().UnixMilli()) / 1000.0
	}}
}

// LoxFunction is a user-defined function or method together with the scope it closes over.
type LoxFunction struct {
	declaration   *FunctionStmt
	closure       *Environment
	isInitializer bool
}

// Bind returns a copy of this method with "this" pointing at the given instance.
func (f *LoxFunction) Bind(instance *LoxInstance) *LoxFunction {
	env := NewEnvironment(f.closure)
	env.Define("this", instance)
	return &LoxFunction{declaration: f.declaration, closure: env, isInitializer: f.isInitializer}
}

func (f *LoxFunction) Arity() int { return len(f.declaration.Params) }

func (f *LoxFunction) Call(interpreter *Interpreter, arguments []any) any {
	env := NewEnvironment(f.closure)
	for i, param := range f.declaration.Params {
		env.Define(param.Lexeme, arguments[i])
	}
	value, _ := interpreter.executeBlock(f.declaration.Body, env)
	// Init always hands back the instance, even after a bare "return;".
	if f.isInitializer {
		return f.closure.GetAt(0, "this")
	}
	return value
}

func (f *LoxFunction) String() string { return "<fn " + f.declaration.Name.Lexeme + ">" }

// LoxClass is a class; calling it makes an instance.
type LoxClass struct {
	name       string
	superclass *LoxClass
	methods    map[string]*LoxFunction
}

// FindMethod looks in this class first, then up the chain of superclasses.
func (c *LoxClass) FindMethod(name string) *LoxFunction {
	for class := c; class != nil; class = class.superclass {
		if m, ok := class.methods[name]; ok {
			return m
		}
	}
	return nil
}

// Call makes an instance and runs init, if there is one, with the arguments.
func (c *LoxClass) Call(interpreter *Interpreter, arguments []any) any {
	instance := &LoxInstance{class: c, fields: map[string]any{}}
	if initializer := c.FindMethod("init"); initializer != nil {
		initializer.Bind(instance).Call(interpreter, arguments)
	}
	return instance
}

func (c *LoxClass) Arity() int {
	if initializer := c.FindMethod("init"); initializer != nil {
		return initializer.Arity()
	}
	return 0
}

func (c *LoxClass) String() string { return c.name }

type LoxInstance struct {
	class  *LoxClass
	fields map[string]any
}

// Get looks up a property. Fields win over methods, so a field can shadow a method of the same name.
func (i *LoxInstance) Get(name *Token) any {
	if v, ok := i.fields[name.Lexeme]; ok {
		return v
	}
	if method := i.class.FindMethod(name.Lexeme); method != nil {
		return method.Bind(i)
	}
	panic(&RuntimeError{Token: name, Message: "Undefined property '" + name.Lexeme + "'."})
}

func (i *LoxInstance) Set(name *Token, value any) {
	i.fields[name.Lexeme] = value
}

func (i *LoxInstance) String() string { return i.class.name + " instance" }
