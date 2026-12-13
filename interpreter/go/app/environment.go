package main

// Environment is one scope's variables, plus a link to the scope around it.
type Environment struct {
	enclosing *Environment
	values    map[string]any
}

func NewEnvironment(enclosing *Environment) *Environment {
	return &Environment{enclosing: enclosing, values: map[string]any{}}
}

// Define binds a name in this scope. Redefining is fine: at the top level, var a = 1; var a = 2; is allowed.
func (e *Environment) Define(name string, value any) {
	e.values[name] = value
}

// Get is only used for globals. Locals are found by distance, through GetAt.
func (e *Environment) Get(name *Token) any {
	for env := e; env != nil; env = env.enclosing {
		if v, ok := env.values[name.Lexeme]; ok {
			return v
		}
	}
	panic(&RuntimeError{Token: name, Message: "Undefined variable '" + name.Lexeme + "'."})
}

func (e *Environment) Assign(name *Token, value any) {
	for env := e; env != nil; env = env.enclosing {
		if _, ok := env.values[name.Lexeme]; ok {
			env.values[name.Lexeme] = value
			return
		}
	}
	panic(&RuntimeError{Token: name, Message: "Undefined variable '" + name.Lexeme + "'."})
}

func (e *Environment) GetAt(distance int, name string) any {
	return e.ancestor(distance).values[name]
}

func (e *Environment) AssignAt(distance int, name *Token, value any) {
	e.ancestor(distance).values[name.Lexeme] = value
}

func (e *Environment) ancestor(distance int) *Environment {
	env := e
	for i := 0; i < distance; i++ {
		env = env.enclosing
	}
	return env
}
