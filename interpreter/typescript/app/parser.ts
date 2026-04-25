import type { Token, TokenType } from "./token.ts";
import type { Expr, FunctionStmt, Stmt, VariableExpr } from "./ast.ts";
import type { Reporter } from "./reporter.ts";

/** Thrown to unwind out of a rule after a syntax error has been reported. */
class ParseError extends Error { }

const MAX_ARGUMENTS = 255;

/**
 * A recursive descent parser: one method per grammar rule, from lowest
 * precedence (assignment) down to the tightest (primary). After an error it
 * skips ahead to the next statement, so one mistake doesn't hide the others.
 */
export class Parser {
  private readonly tokens: Token[];
  private readonly reporter: Reporter;
  private current = 0;

  constructor(tokens: Token[], reporter: Reporter) {
    this.tokens = tokens;
    this.reporter = reporter;
  }

  /** For the parse and evaluate commands, where the input is one expression. Null after an error. */
  parseExpression(): Expr | null {
    try {
      return this.expression();
    } catch (error) {
      if (error instanceof ParseError) {
        return null;
      }
      throw error;
    }
  }

  parseProgram(): Stmt[] {
    const statements: Stmt[] = [];
    while (!this.isAtEnd()) {
      const statement = this.declaration();
      if (statement !== null) {
        statements.push(statement);
      }
    }
    return statements;
  }

  private declaration(): Stmt | null {
    try {
      if (this.match("CLASS")) {
        return this.classDeclaration();
      }
      if (this.match("FUN")) {
        return this.function("function");
      }
      if (this.match("VAR")) {
        return this.varDeclaration();
      }
      return this.statement();
    } catch (error) {
      if (error instanceof ParseError) {
        this.synchronize();
        return null;
      }
      throw error;
    }
  }

  private classDeclaration(): Stmt {
    const name = this.consume("IDENTIFIER", "Expect class name.");
    let superclass: VariableExpr | null = null;
    if (this.match("LESS")) {
      this.consume("IDENTIFIER", "Expect superclass name.");
      superclass = { kind: "Variable", name: this.previous() };
    }

    this.consume("LEFT_BRACE", "Expect '{' before class body.");
    const methods: FunctionStmt[] = [];
    while (!this.check("RIGHT_BRACE") && !this.isAtEnd()) {
      methods.push(this.function("method"));
    }
    this.consume("RIGHT_BRACE", "Expect '}' after class body.");
    return { kind: "Class", name, superclass, methods };
  }

  private function(kind: string): FunctionStmt {
    const name = this.consume("IDENTIFIER", "Expect " + kind + " name.");
    this.consume("LEFT_PAREN", "Expect '(' after " + kind + " name.");
    const params: Token[] = [];
    if (!this.check("RIGHT_PAREN")) {
      do {
        if (params.length >= MAX_ARGUMENTS) {
          this.error(this.peek(), "Can't have more than 255 parameters.");
        }
        params.push(this.consume("IDENTIFIER", "Expect parameter name."));
      } while (this.match("COMMA"));
    }
    this.consume("RIGHT_PAREN", "Expect ')' after parameters.");
    this.consume("LEFT_BRACE", "Expect '{' before " + kind + " body.");
    return { kind: "Function", name, params, body: this.block() };
  }

  private varDeclaration(): Stmt {
    const name = this.consume("IDENTIFIER", "Expect variable name.");
    const initializer = this.match("EQUAL") ? this.expression() : null;
    this.consume("SEMICOLON", "Expect ';' after variable declaration.");
    return { kind: "Var", name, initializer };
  }

  private statement(): Stmt {
    if (this.match("FOR")) {
      return this.forStatement();
    }
    if (this.match("IF")) {
      return this.ifStatement();
    }
    if (this.match("PRINT")) {
      const expression = this.expression();
      this.consume("SEMICOLON", "Expect ';' after value.");
      return { kind: "Print", expression };
    }
    if (this.match("RETURN")) {
      return this.returnStatement();
    }
    if (this.match("WHILE")) {
      this.consume("LEFT_PAREN", "Expect '(' after 'while'.");
      const condition = this.expression();
      this.consume("RIGHT_PAREN", "Expect ')' after condition.");
      return { kind: "While", condition, body: this.statement() };
    }
    if (this.match("LEFT_BRACE")) {
      return { kind: "Block", statements: this.block() };
    }
    const expression = this.expression();
    this.consume("SEMICOLON", "Expect ';' after expression.");
    return { kind: "Expression", expression };
  }

  /** There's no for loop at runtime. It becomes a while loop wrapped in a block. */
  private forStatement(): Stmt {
    this.consume("LEFT_PAREN", "Expect '(' after 'for'.");
    let initializer: Stmt | null;
    if (this.match("SEMICOLON")) {
      initializer = null;
    } else if (this.match("VAR")) {
      initializer = this.varDeclaration();
    } else {
      const expression = this.expression();
      this.consume("SEMICOLON", "Expect ';' after expression.");
      initializer = { kind: "Expression", expression };
    }

    const condition: Expr = this.check("SEMICOLON") ? { kind: "Literal", value: true } : this.expression();
    this.consume("SEMICOLON", "Expect ';' after loop condition.");
    const increment = this.check("RIGHT_PAREN") ? null : this.expression();
    this.consume("RIGHT_PAREN", "Expect ')' after for clauses.");

    let body = this.statement();
    if (increment !== null) {
      body = { kind: "Block", statements: [body, { kind: "Expression", expression: increment }] };
    }
    const loop: Stmt = { kind: "While", condition, body };
    return initializer === null ? loop : { kind: "Block", statements: [initializer, loop] };
  }

  private ifStatement(): Stmt {
    this.consume("LEFT_PAREN", "Expect '(' after 'if'.");
    const condition = this.expression();
    this.consume("RIGHT_PAREN", "Expect ')' after if condition.");
    const thenBranch = this.statement();
    // An else belongs to the nearest if, which is what grabbing it right here does.
    const elseBranch = this.match("ELSE") ? this.statement() : null;
    return { kind: "If", condition, thenBranch, elseBranch };
  }

  private returnStatement(): Stmt {
    const keyword = this.previous();
    const value = this.check("SEMICOLON") ? null : this.expression();
    this.consume("SEMICOLON", "Expect ';' after return value.");
    return { kind: "Return", keyword, value };
  }

  private block(): Stmt[] {
    const statements: Stmt[] = [];
    while (!this.check("RIGHT_BRACE") && !this.isAtEnd()) {
      const statement = this.declaration();
      if (statement !== null) {
        statements.push(statement);
      }
    }
    this.consume("RIGHT_BRACE", "Expect '}' after block.");
    return statements;
  }

  private expression(): Expr {
    return this.assignment();
  }

  private assignment(): Expr {
    const target = this.or();
    if (this.match("EQUAL")) {
      const equals = this.previous();
      const value = this.assignment(); // right associative: a = b = c
      // We only learn this was an assignment after parsing the left side, so check it's something assignable.
      if (target.kind === "Variable") {
        return { kind: "Assign", name: target.name, value };
      }
      if (target.kind === "Get") {
        return { kind: "Set", object: target.object, name: target.name, value };
      }
      this.error(equals, "Invalid assignment target.");
    }
    return target;
  }

  private or(): Expr {
    let expr = this.and();
    while (this.match("OR")) {
      const operator = this.previous();
      expr = { kind: "Logical", left: expr, operator, right: this.and() };
    }
    return expr;
  }

  private and(): Expr {
    let expr = this.equality();
    while (this.match("AND")) {
      const operator = this.previous();
      expr = { kind: "Logical", left: expr, operator, right: this.equality() };
    }
    return expr;
  }

  private binaryLevel(next: () => Expr, ...types: TokenType[]): Expr {
    let expr = next();
    while (this.match(...types)) {
      const operator = this.previous();
      expr = { kind: "Binary", left: expr, operator, right: next() };
    }
    return expr;
  }

  private equality(): Expr {
    return this.binaryLevel(() => this.comparison(), "BANG_EQUAL", "EQUAL_EQUAL");
  }

  private comparison(): Expr {
    return this.binaryLevel(() => this.term(), "GREATER", "GREATER_EQUAL", "LESS", "LESS_EQUAL");
  }

  private term(): Expr {
    return this.binaryLevel(() => this.factor(), "MINUS", "PLUS");
  }

  private factor(): Expr {
    return this.binaryLevel(() => this.unary(), "SLASH", "STAR");
  }

  private unary(): Expr {
    if (this.match("BANG", "MINUS")) {
      const operator = this.previous();
      return { kind: "Unary", operator, right: this.unary() };
    }
    return this.call();
  }

  private call(): Expr {
    let expr = this.primary();
    while (true) {
      if (this.match("LEFT_PAREN")) {
        expr = this.finishCall(expr);
      } else if (this.match("DOT")) {
        expr = { kind: "Get", object: expr, name: this.consume("IDENTIFIER", "Expect property name after '.'.") };
      } else {
        return expr;
      }
    }
  }

  private finishCall(callee: Expr): Expr {
    const args: Expr[] = [];
    if (!this.check("RIGHT_PAREN")) {
      do {
        if (args.length >= MAX_ARGUMENTS) {
          this.error(this.peek(), "Can't have more than 255 arguments.");
        }
        args.push(this.expression());
      } while (this.match("COMMA"));
    }
    const paren = this.consume("RIGHT_PAREN", "Expect ')' after arguments.");
    return { kind: "Call", callee, paren, args };
  }

  private primary(): Expr {
    if (this.match("FALSE")) {
      return { kind: "Literal", value: false };
    }
    if (this.match("TRUE")) {
      return { kind: "Literal", value: true };
    }
    if (this.match("NIL")) {
      return { kind: "Literal", value: null };
    }
    if (this.match("NUMBER", "STRING")) {
      return { kind: "Literal", value: this.previous().literal };
    }
    if (this.match("SUPER")) {
      const keyword = this.previous();
      this.consume("DOT", "Expect '.' after 'super'.");
      return { kind: "Super", keyword, method: this.consume("IDENTIFIER", "Expect superclass method name.") };
    }
    if (this.match("THIS")) {
      return { kind: "This", keyword: this.previous() };
    }
    if (this.match("IDENTIFIER")) {
      return { kind: "Variable", name: this.previous() };
    }
    if (this.match("LEFT_PAREN")) {
      const expression = this.expression();
      this.consume("RIGHT_PAREN", "Expect ')' after expression.");
      return { kind: "Grouping", expression };
    }
    throw this.error(this.peek(), "Expect expression.");
  }

  private match(...types: TokenType[]): boolean {
    for (const type of types) {
      if (this.check(type)) {
        this.advance();
        return true;
      }
    }
    return false;
  }

  private consume(type: TokenType, message: string): Token {
    if (this.check(type)) {
      return this.advance();
    }
    throw this.error(this.peek(), message);
  }

  private check(type: TokenType): boolean {
    return !this.isAtEnd() && this.peek().type === type;
  }

  private advance(): Token {
    if (!this.isAtEnd()) {
      this.current++;
    }
    return this.previous();
  }

  private isAtEnd(): boolean {
    return this.peek().type === "EOF";
  }

  private peek(): Token {
    return this.tokens[this.current];
  }

  private previous(): Token {
    return this.tokens[this.current - 1];
  }

  /** Reports the error and hands back an exception, for the caller to throw if it needs to unwind. */
  private error(token: Token, message: string): ParseError {
    this.reporter.errorAt(token, message);
    return new ParseError();
  }

  /** Skips tokens until we're probably at the start of a fresh statement. */
  private synchronize(): void {
    this.advance();
    while (!this.isAtEnd()) {
      if (this.previous().type === "SEMICOLON") {
        return;
      }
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
