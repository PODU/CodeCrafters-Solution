package main

// Parser is a recursive descent parser: one method per grammar rule, from lowest
// precedence (assignment) down to the tightest (primary). After an error it
// skips ahead to the next statement, so one mistake doesn't hide the others.
type Parser struct {
	tokens   []*Token
	reporter *Reporter
	current  int
}

// parseError unwinds the parser (via panic) back to the nearest declaration.
type parseError struct{}

const maxArguments = 255

func NewParser(tokens []*Token, reporter *Reporter) *Parser {
	return &Parser{tokens: tokens, reporter: reporter}
}

// ParseExpression is for the parse and evaluate commands, where the input is one expression.
// It returns nil after an error.
func (p *Parser) ParseExpression() (expr Expr) {
	defer func() {
		if r := recover(); r != nil {
			if _, ok := r.(parseError); !ok {
				panic(r)
			}
			expr = nil
		}
	}()
	return p.expression()
}

func (p *Parser) ParseProgram() []Stmt {
	var statements []Stmt
	for !p.isAtEnd() {
		if stmt := p.declaration(); stmt != nil {
			statements = append(statements, stmt)
		}
	}
	return statements
}

func (p *Parser) declaration() (stmt Stmt) {
	defer func() {
		if r := recover(); r != nil {
			if _, ok := r.(parseError); !ok {
				panic(r)
			}
			p.synchronize()
			stmt = nil
		}
	}()
	if p.match(CLASS) {
		return p.classDeclaration()
	}
	if p.match(FUN) {
		return p.function("function")
	}
	if p.match(VAR) {
		return p.varDeclaration()
	}
	return p.statement()
}

func (p *Parser) classDeclaration() Stmt {
	name := p.consume(IDENTIFIER, "Expect class name.")
	var superclass *VariableExpr
	if p.match(LESS) {
		p.consume(IDENTIFIER, "Expect superclass name.")
		superclass = &VariableExpr{Name: p.previous()}
	}

	p.consume(LEFT_BRACE, "Expect '{' before class body.")
	var methods []*FunctionStmt
	for !p.check(RIGHT_BRACE) && !p.isAtEnd() {
		methods = append(methods, p.function("method"))
	}
	p.consume(RIGHT_BRACE, "Expect '}' after class body.")
	return &ClassStmt{Name: name, Superclass: superclass, Methods: methods}
}

func (p *Parser) function(kind string) *FunctionStmt {
	name := p.consume(IDENTIFIER, "Expect "+kind+" name.")
	p.consume(LEFT_PAREN, "Expect '(' after "+kind+" name.")
	var params []*Token
	if !p.check(RIGHT_PAREN) {
		for {
			if len(params) >= maxArguments {
				p.error(p.peek(), "Can't have more than 255 parameters.")
			}
			params = append(params, p.consume(IDENTIFIER, "Expect parameter name."))
			if !p.match(COMMA) {
				break
			}
		}
	}
	p.consume(RIGHT_PAREN, "Expect ')' after parameters.")
	p.consume(LEFT_BRACE, "Expect '{' before "+kind+" body.")
	return &FunctionStmt{Name: name, Params: params, Body: p.block()}
}

func (p *Parser) varDeclaration() Stmt {
	name := p.consume(IDENTIFIER, "Expect variable name.")
	var initializer Expr
	if p.match(EQUAL) {
		initializer = p.expression()
	}
	p.consume(SEMICOLON, "Expect ';' after variable declaration.")
	return &VarStmt{Name: name, Initializer: initializer}
}

func (p *Parser) statement() Stmt {
	if p.match(FOR) {
		return p.forStatement()
	}
	if p.match(IF) {
		return p.ifStatement()
	}
	if p.match(PRINT) {
		value := p.expression()
		p.consume(SEMICOLON, "Expect ';' after value.")
		return &PrintStmt{Expression: value}
	}
	if p.match(RETURN) {
		return p.returnStatement()
	}
	if p.match(WHILE) {
		p.consume(LEFT_PAREN, "Expect '(' after 'while'.")
		condition := p.expression()
		p.consume(RIGHT_PAREN, "Expect ')' after condition.")
		return &WhileStmt{Condition: condition, Body: p.statement()}
	}
	if p.match(LEFT_BRACE) {
		return &BlockStmt{Statements: p.block()}
	}
	expr := p.expression()
	p.consume(SEMICOLON, "Expect ';' after expression.")
	return &ExpressionStmt{Expression: expr}
}

// forStatement desugars a for loop into a while loop wrapped in a block.
func (p *Parser) forStatement() Stmt {
	p.consume(LEFT_PAREN, "Expect '(' after 'for'.")
	var initializer Stmt
	switch {
	case p.match(SEMICOLON):
	case p.match(VAR):
		initializer = p.varDeclaration()
	default:
		expr := p.expression()
		p.consume(SEMICOLON, "Expect ';' after expression.")
		initializer = &ExpressionStmt{Expression: expr}
	}

	var condition Expr
	if p.check(SEMICOLON) {
		condition = &LiteralExpr{Value: true}
	} else {
		condition = p.expression()
	}
	p.consume(SEMICOLON, "Expect ';' after loop condition.")
	var increment Expr
	if !p.check(RIGHT_PAREN) {
		increment = p.expression()
	}
	p.consume(RIGHT_PAREN, "Expect ')' after for clauses.")

	body := p.statement()
	if increment != nil {
		body = &BlockStmt{Statements: []Stmt{body, &ExpressionStmt{Expression: increment}}}
	}
	var loop Stmt = &WhileStmt{Condition: condition, Body: body}
	if initializer == nil {
		return loop
	}
	return &BlockStmt{Statements: []Stmt{initializer, loop}}
}

func (p *Parser) ifStatement() Stmt {
	p.consume(LEFT_PAREN, "Expect '(' after 'if'.")
	condition := p.expression()
	p.consume(RIGHT_PAREN, "Expect ')' after if condition.")
	thenBranch := p.statement()
	// An else belongs to the nearest if, which is what grabbing it right here does.
	var elseBranch Stmt
	if p.match(ELSE) {
		elseBranch = p.statement()
	}
	return &IfStmt{Condition: condition, ThenBranch: thenBranch, ElseBranch: elseBranch}
}

func (p *Parser) returnStatement() Stmt {
	keyword := p.previous()
	var value Expr
	if !p.check(SEMICOLON) {
		value = p.expression()
	}
	p.consume(SEMICOLON, "Expect ';' after return value.")
	return &ReturnStmt{Keyword: keyword, Value: value}
}

func (p *Parser) block() []Stmt {
	statements := []Stmt{}
	for !p.check(RIGHT_BRACE) && !p.isAtEnd() {
		if stmt := p.declaration(); stmt != nil {
			statements = append(statements, stmt)
		}
	}
	p.consume(RIGHT_BRACE, "Expect '}' after block.")
	return statements
}

func (p *Parser) expression() Expr {
	return p.assignment()
}

func (p *Parser) assignment() Expr {
	target := p.or()
	if p.match(EQUAL) {
		equals := p.previous()
		value := p.assignment() // right associative: a = b = c
		switch t := target.(type) {
		case *VariableExpr:
			return &AssignExpr{Name: t.Name, Value: value}
		case *GetExpr:
			return &SetExpr{Object: t.Object, Name: t.Name, Value: value}
		}
		p.error(equals, "Invalid assignment target.")
	}
	return target
}

func (p *Parser) or() Expr {
	expr := p.and()
	for p.match(OR) {
		operator := p.previous()
		expr = &LogicalExpr{Left: expr, Operator: operator, Right: p.and()}
	}
	return expr
}

func (p *Parser) and() Expr {
	expr := p.equality()
	for p.match(AND) {
		operator := p.previous()
		expr = &LogicalExpr{Left: expr, Operator: operator, Right: p.equality()}
	}
	return expr
}

func (p *Parser) binaryLevel(next func() Expr, types ...TokenType) Expr {
	expr := next()
	for p.match(types...) {
		operator := p.previous()
		expr = &BinaryExpr{Left: expr, Operator: operator, Right: next()}
	}
	return expr
}

func (p *Parser) equality() Expr {
	return p.binaryLevel(p.comparison, BANG_EQUAL, EQUAL_EQUAL)
}

func (p *Parser) comparison() Expr {
	return p.binaryLevel(p.term, GREATER, GREATER_EQUAL, LESS, LESS_EQUAL)
}

func (p *Parser) term() Expr {
	return p.binaryLevel(p.factor, MINUS, PLUS)
}

func (p *Parser) factor() Expr {
	return p.binaryLevel(p.unary, SLASH, STAR)
}

func (p *Parser) unary() Expr {
	if p.match(BANG, MINUS) {
		operator := p.previous()
		return &UnaryExpr{Operator: operator, Right: p.unary()}
	}
	return p.call()
}

func (p *Parser) call() Expr {
	expr := p.primary()
	for {
		if p.match(LEFT_PAREN) {
			expr = p.finishCall(expr)
		} else if p.match(DOT) {
			expr = &GetExpr{Object: expr, Name: p.consume(IDENTIFIER, "Expect property name after '.'.")}
		} else {
			return expr
		}
	}
}

func (p *Parser) finishCall(callee Expr) Expr {
	var arguments []Expr
	if !p.check(RIGHT_PAREN) {
		for {
			if len(arguments) >= maxArguments {
				p.error(p.peek(), "Can't have more than 255 arguments.")
			}
			arguments = append(arguments, p.expression())
			if !p.match(COMMA) {
				break
			}
		}
	}
	paren := p.consume(RIGHT_PAREN, "Expect ')' after arguments.")
	return &CallExpr{Callee: callee, Paren: paren, Arguments: arguments}
}

func (p *Parser) primary() Expr {
	if p.match(FALSE) {
		return &LiteralExpr{Value: false}
	}
	if p.match(TRUE) {
		return &LiteralExpr{Value: true}
	}
	if p.match(NIL) {
		return &LiteralExpr{Value: nil}
	}
	if p.match(NUMBER, STRING) {
		return &LiteralExpr{Value: p.previous().Literal}
	}
	if p.match(SUPER) {
		keyword := p.previous()
		p.consume(DOT, "Expect '.' after 'super'.")
		return &SuperExpr{Keyword: keyword, Method: p.consume(IDENTIFIER, "Expect superclass method name.")}
	}
	if p.match(THIS) {
		return &ThisExpr{Keyword: p.previous()}
	}
	if p.match(IDENTIFIER) {
		return &VariableExpr{Name: p.previous()}
	}
	if p.match(LEFT_PAREN) {
		expr := p.expression()
		p.consume(RIGHT_PAREN, "Expect ')' after expression.")
		return &GroupingExpr{Expression: expr}
	}
	panic(p.error(p.peek(), "Expect expression."))
}

func (p *Parser) match(types ...TokenType) bool {
	for _, t := range types {
		if p.check(t) {
			p.advance()
			return true
		}
	}
	return false
}

func (p *Parser) consume(t TokenType, message string) *Token {
	if p.check(t) {
		return p.advance()
	}
	panic(p.error(p.peek(), message))
}

func (p *Parser) check(t TokenType) bool {
	return !p.isAtEnd() && p.peek().Type == t
}

func (p *Parser) advance() *Token {
	if !p.isAtEnd() {
		p.current++
	}
	return p.previous()
}

func (p *Parser) isAtEnd() bool { return p.peek().Type == EOF }

func (p *Parser) peek() *Token { return p.tokens[p.current] }

func (p *Parser) previous() *Token { return p.tokens[p.current-1] }

// error reports the problem and returns a parseError for the caller to panic with if it needs to unwind.
func (p *Parser) error(token *Token, message string) parseError {
	p.reporter.ErrorAt(token, message)
	return parseError{}
}

// synchronize skips tokens until we're probably at the start of a fresh statement.
func (p *Parser) synchronize() {
	p.advance()
	for !p.isAtEnd() {
		if p.previous().Type == SEMICOLON {
			return
		}
		switch p.peek().Type {
		case CLASS, FUN, VAR, FOR, IF, WHILE, PRINT, RETURN:
			return
		}
		p.advance()
	}
}
