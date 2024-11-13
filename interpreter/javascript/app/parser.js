import * as Ast from "./ast.js";

/** Thrown to unwind after a syntax error; the error itself has already been reported. */
class ParseError {}

const MAX_ARGUMENTS = 255;

/**
 * A recursive descent parser: one method per grammar rule, from lowest
 * precedence (assignment) down to the tightest (primary). After an error it
 * skips ahead to the next statement, so one mistake doesn't hide the others.
 */
export class Parser {
  constructor(tokens, reporter) {
    this.tokens = tokens;
    this.reporter = reporter;
    this.current = 0;
  }

  /** For the parse and evaluate commands, where the input is one expression. Null after an error. */
  parseExpression() {
    try {
      return this.expression();
    } catch (error) {
      if (error instanceof ParseError) return null;
      throw error;
    }
  }

  parseProgram() {
    const statements = [];
    while (!this.isAtEnd()) {
      const statement = this.declaration();
      if (statement !== null) statements.push(statement);
    }
    return statements;
  }

  declaration() {
    try {
      if (this.match("CLASS")) return this.classDeclaration();
      if (this.match("FUN")) return this.function("function");
      if (this.match("VAR")) return this.varDeclaration();
      return this.statement();
    } catch (error) {
      if (!(error instanceof ParseError)) throw error;
      this.synchronize();
      return null;
    }
  }

  classDeclaration() {
    const name = this.consume("IDENTIFIER", "Expect class name.");
    let superclass = null;
    if (this.match("LESS")) {
      this.consume("IDENTIFIER", "Expect superclass name.");
      superclass = new Ast.Variable(this.previous());
    }
    this.consume("LEFT_BRACE", "Expect '{' before class body.");
    const methods = [];
    while (!this.check("RIGHT_BRACE") && !this.isAtEnd()) {
      methods.push(this.function("method"));
    }
    this.consume("RIGHT_BRACE", "Expect '}' after class body.");
    return new Ast.ClassStmt(name, superclass, methods);
  }

  function(kind) {
    const name = this.consume("IDENTIFIER", `Expect ${kind} name.`);
    this.consume("LEFT_PAREN", `Expect '(' after ${kind} name.`);
    const parameters = [];
    if (!this.check("RIGHT_PAREN")) {
      do {
        if (parameters.length >= MAX_ARGUMENTS) {
          this.error(this.peek(), "Can't have more than 255 parameters.");
        }
        parameters.push(this.consume("IDENTIFIER", "Expect parameter name."));
      } while (this.match("COMMA"));
    }
    this.consume("RIGHT_PAREN", "Expect ')' after parameters.");
    this.consume("LEFT_BRACE", `Expect '{' before ${kind} body.`);
    return new Ast.FunctionStmt(name, parameters, this.block());
  }

  varDeclaration() {
    const name = this.consume("IDENTIFIER", "Expect variable name.");
    const initializer = this.match("EQUAL") ? this.expression() : null;
    this.consume("SEMICOLON", "Expect ';' after variable declaration.");
    return new Ast.Var(name, initializer);
  }

  statement() {
    if (this.match("FOR")) return this.forStatement();
    if (this.match("IF")) return this.ifStatement();
    if (this.match("PRINT")) {
      const value = this.expression();
      this.consume("SEMICOLON", "Expect ';' after value.");
      return new Ast.Print(value);
    }
    if (this.match("RETURN")) return this.returnStatement();
    if (this.match("WHILE")) {
      this.consume("LEFT_PAREN", "Expect '(' after 'while'.");
      const condition = this.expression();
      this.consume("RIGHT_PAREN", "Expect ')' after condition.");
      return new Ast.While(condition, this.statement());
    }
    if (this.match("LEFT_BRACE")) return new Ast.Block(this.block());
    const expression = this.expression();
    this.consume("SEMICOLON", "Expect ';' after expression.");
    return new Ast.ExpressionStmt(expression);
  }

  /** There's no for loop at runtime. It becomes a while loop wrapped in a block. */
  forStatement() {
    this.consume("LEFT_PAREN", "Expect '(' after 'for'.");
    let initializer;
    if (this.match("SEMICOLON")) {
      initializer = null;
    } else if (this.match("VAR")) {
      initializer = this.varDeclaration();
    } else {
      const expression = this.expression();
      this.consume("SEMICOLON", "Expect ';' after expression.");
      initializer = new Ast.ExpressionStmt(expression);
    }

    const condition = this.check("SEMICOLON") ? new Ast.Literal(true) : this.expression();
    this.consume("SEMICOLON", "Expect ';' after loop condition.");
    const increment = this.check("RIGHT_PAREN") ? null : this.expression();
    this.consume("RIGHT_PAREN", "Expect ')' after for clauses.");

    let body = this.statement();
    if (increment !== null) body = new Ast.Block([body, new Ast.ExpressionStmt(increment)]);
    const loop = new Ast.While(condition, body);
    return initializer === null ? loop : new Ast.Block([initializer, loop]);
  }

  ifStatement() {
    this.consume("LEFT_PAREN", "Expect '(' after 'if'.");
    const condition = this.expression();
    this.consume("RIGHT_PAREN", "Expect ')' after if condition.");
    const thenBranch = this.statement();
    // An else belongs to the nearest if, which is what grabbing it right here does.
    const elseBranch = this.match("ELSE") ? this.statement() : null;
    return new Ast.If(condition, thenBranch, elseBranch);
  }

  returnStatement() {
    const keyword = this.previous();
    const value = this.check("SEMICOLON") ? null : this.expression();
    this.consume("SEMICOLON", "Expect ';' after return value.");
    return new Ast.Return(keyword, value);
  }

  block() {
    const statements = [];
    while (!this.check("RIGHT_BRACE") && !this.isAtEnd()) {
      const statement = this.declaration();
      if (statement !== null) statements.push(statement);
    }
    this.consume("RIGHT_BRACE", "Expect '}' after block.");
    return statements;
  }

  expression() {
    return this.assignment();
  }

  assignment() {
    const target = this.or();
    if (this.match("EQUAL")) {
      const equals = this.previous();
      const value = this.assignment(); // right associative: a = b = c
      // We only learn this was an assignment after parsing the left side, so check it's assignable.
      if (target instanceof Ast.Variable) return new Ast.Assign(target.name, value);
      if (target instanceof Ast.Get) return new Ast.SetExpr(target.object, target.name, value);
      this.error(equals, "Invalid assignment target.");
    }
    return target;
  }

  or() {
    let expr = this.and();
    while (this.match("OR")) {
      const operator = this.previous();
      expr = new Ast.Logical(expr, operator, this.and());
    }
    return expr;
  }

  and() {
    let expr = this.equality();
    while (this.match("AND")) {
      const operator = this.previous();
      expr = new Ast.Logical(expr, operator, this.equality());
    }
    return expr;
  }

  binaryLevel(next, ...types) {
    let expr = next.call(this);
    while (this.match(...types)) {
      const operator = this.previous();
      expr = new Ast.Binary(expr, operator, next.call(this));
    }
    return expr;
  }

  equality() {
    return this.binaryLevel(this.comparison, "BANG_EQUAL", "EQUAL_EQUAL");
  }

  comparison() {
    return this.binaryLevel(this.term, "GREATER", "GREATER_EQUAL", "LESS", "LESS_EQUAL");
  }

  term() {
    return this.binaryLevel(this.factor, "MINUS", "PLUS");
  }

  factor() {
    return this.binaryLevel(this.unary, "SLASH", "STAR");
  }

  unary() {
    if (this.match("BANG", "MINUS")) {
      const operator = this.previous();
      return new Ast.Unary(operator, this.unary());
    }
    return this.call();
  }

  call() {
    let expr = this.primary();
    while (true) {
      if (this.match("LEFT_PAREN")) {
        expr = this.finishCall(expr);
      } else if (this.match("DOT")) {
        expr = new Ast.Get(expr, this.consume("IDENTIFIER", "Expect property name after '.'."));
      } else {
        return expr;
      }
    }
  }

  finishCall(callee) {
    const args = [];
    if (!this.check("RIGHT_PAREN")) {
      do {
        if (args.length >= MAX_ARGUMENTS) {
          this.error(this.peek(), "Can't have more than 255 arguments.");
        }
        args.push(this.expression());
      } while (this.match("COMMA"));
    }
    const paren = this.consume("RIGHT_PAREN", "Expect ')' after arguments.");
    return new Ast.Call(callee, paren, args);
  }

  primary() {
    if (this.match("FALSE")) return new Ast.Literal(false);
    if (this.match("TRUE")) return new Ast.Literal(true);
    if (this.match("NIL")) return new Ast.Literal(null);
    if (this.match("NUMBER", "STRING")) return new Ast.Literal(this.previous().literal);
    if (this.match("SUPER")) {
      const keyword = this.previous();
      this.consume("DOT", "Expect '.' after 'super'.");
      return new Ast.Super(keyword, this.consume("IDENTIFIER", "Expect superclass method name."));
    }
    if (this.match("THIS")) return new Ast.This(this.previous());
    if (this.match("IDENTIFIER")) return new Ast.Variable(this.previous());
    if (this.match("LEFT_PAREN")) {
      const expr = this.expression();
      this.consume("RIGHT_PAREN", "Expect ')' after expression.");
      return new Ast.Grouping(expr);
    }
    throw this.error(this.peek(), "Expect expression.");
  }

  match(...types) {
    for (const type of types) {
      if (this.check(type)) {
        this.advance();
        return true;
      }
    }
    return false;
  }

  consume(type, message) {
    if (this.check(type)) return this.advance();
    throw this.error(this.peek(), message);
  }

  check(type) {
    return !this.isAtEnd() && this.peek().type === type;
  }

  advance() {
    if (!this.isAtEnd()) this.current++;
    return this.previous();
  }

  isAtEnd() {
    return this.peek().type === "EOF";
  }

  peek() {
    return this.tokens[this.current];
  }

  previous() {
    return this.tokens[this.current - 1];
  }

  // Reports, and returns the exception so the caller can throw it if it needs to unwind.
  error(token, message) {
    this.reporter.errorAt(token, message);
    return new ParseError();
  }

  /** Skips tokens until we're probably at the start of a fresh statement. */
  synchronize() {
    this.advance();
    while (!this.isAtEnd()) {
      if (this.previous().type === "SEMICOLON") return;
      switch (this.peek().type) {
        case "CLASS": case "FUN": case "VAR": case "FOR":
        case "IF": case "WHILE": case "PRINT": case "RETURN":
          return;
        default:
          this.advance();
      }
    }
  }
}
