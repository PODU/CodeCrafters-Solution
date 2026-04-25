import type { Expr, FunctionStmt, Stmt } from "./ast.ts";
import type { Token } from "./token.ts";
import type { Reporter } from "./reporter.ts";
import type { Interpreter } from "./interpreter.ts";

type FunctionKind = "NONE" | "FUNCTION" | "METHOD" | "INITIALIZER";
type ClassKind = "NONE" | "CLASS" | "SUBCLASS";

/**
 * Runs once over the program before it executes. It works out, for every
 * variable use, how many scopes out its declaration lives, so a closure keeps
 * seeing the variable it closed over even if a same-named one appears later.
 * It also catches mistakes like returning from top-level code.
 */
export class Resolver {
  private readonly interpreter: Interpreter;
  private readonly reporter: Reporter;

  // Each scope maps a name to whether its initializer has finished. Globals aren't tracked.
  // The innermost scope is the last element.
  private readonly scopes: Map<string, boolean>[] = [];
  private currentFunction: FunctionKind = "NONE";
  private currentClass: ClassKind = "NONE";

  constructor(interpreter: Interpreter, reporter: Reporter) {
    this.interpreter = interpreter;
    this.reporter = reporter;
  }

  resolve(statements: Stmt[]): void {
    for (const statement of statements) {
      this.resolveStmt(statement);
    }
  }

  private resolveStmt(stmt: Stmt): void {
    switch (stmt.kind) {
      case "Block":
        this.beginScope();
        this.resolve(stmt.statements);
        this.endScope();
        break;
      case "Var":
        this.declareName(stmt.name);
        if (stmt.initializer !== null) {
          this.resolveExpr(stmt.initializer);
        }
        this.defineName(stmt.name);
        break;
      case "Function":
        // Defined before the body is resolved, so a function can call itself.
        this.declareName(stmt.name);
        this.defineName(stmt.name);
        this.resolveFunction(stmt, "FUNCTION");
        break;
      case "Class":
        this.resolveClass(stmt);
        break;
      case "Expression":
        this.resolveExpr(stmt.expression);
        break;
      case "If":
        this.resolveExpr(stmt.condition);
        this.resolveStmt(stmt.thenBranch);
        if (stmt.elseBranch !== null) {
          this.resolveStmt(stmt.elseBranch);
        }
        break;
      case "Print":
        this.resolveExpr(stmt.expression);
        break;
      case "Return":
        if (this.currentFunction === "NONE") {
          this.reporter.errorAt(stmt.keyword, "Can't return from top-level code.");
        }
        if (stmt.value !== null) {
          if (this.currentFunction === "INITIALIZER") {
            this.reporter.errorAt(stmt.keyword, "Can't return a value from an initializer.");
          }
          this.resolveExpr(stmt.value);
        }
        break;
      case "While":
        this.resolveExpr(stmt.condition);
        this.resolveStmt(stmt.body);
        break;
    }
  }

  private resolveClass(stmt: Extract<Stmt, { kind: "Class" }>): void {
    const enclosingClass = this.currentClass;
    this.currentClass = "CLASS";
    this.declareName(stmt.name);
    this.defineName(stmt.name);

    if (stmt.superclass !== null) {
      if (stmt.name.lexeme === stmt.superclass.name.lexeme) {
        this.reporter.errorAt(stmt.superclass.name, "A class can't inherit from itself.");
      }
      this.currentClass = "SUBCLASS";
      this.resolveExpr(stmt.superclass);
      // Methods of a subclass sit inside an extra scope that holds "super".
      this.beginScope();
      this.innermost().set("super", true);
    }

    this.beginScope();
    this.innermost().set("this", true);
    for (const method of stmt.methods) {
      this.resolveFunction(method, method.name.lexeme === "init" ? "INITIALIZER" : "METHOD");
    }
    this.endScope();

    if (stmt.superclass !== null) {
      this.endScope();
    }
    this.currentClass = enclosingClass;
  }

  private resolveFunction(fn: FunctionStmt, kind: FunctionKind): void {
    const enclosingFunction = this.currentFunction;
    this.currentFunction = kind;
    this.beginScope();
    for (const param of fn.params) {
      this.declareName(param);
      this.defineName(param);
    }
    this.resolve(fn.body);
    this.endScope();
    this.currentFunction = enclosingFunction;
  }

  private resolveExpr(expr: Expr): void {
    switch (expr.kind) {
      case "Variable":
        if (this.scopes.length > 0 && this.innermost().get(expr.name.lexeme) === false) {
          this.reporter.errorAt(expr.name, "Can't read local variable in its own initializer.");
        }
        this.resolveLocal(expr, expr.name);
        break;
      case "Assign":
        this.resolveExpr(expr.value);
        this.resolveLocal(expr, expr.name);
        break;
      case "Binary":
      case "Logical":
        this.resolveExpr(expr.left);
        this.resolveExpr(expr.right);
        break;
      case "Call":
        this.resolveExpr(expr.callee);
        for (const arg of expr.args) {
          this.resolveExpr(arg);
        }
        break;
      case "Get":
        this.resolveExpr(expr.object);
        break;
      case "Set":
        this.resolveExpr(expr.value);
        this.resolveExpr(expr.object);
        break;
      case "Grouping":
        this.resolveExpr(expr.expression);
        break;
      case "Unary":
        this.resolveExpr(expr.right);
        break;
      case "Literal":
        break;
      case "This":
        if (this.currentClass === "NONE") {
          this.reporter.errorAt(expr.keyword, "Can't use 'this' outside of a class.");
        } else {
          this.resolveLocal(expr, expr.keyword);
        }
        break;
      case "Super":
        if (this.currentClass === "NONE") {
          this.reporter.errorAt(expr.keyword, "Can't use 'super' outside of a class.");
        } else if (this.currentClass !== "SUBCLASS") {
          this.reporter.errorAt(expr.keyword, "Can't use 'super' in a class with no superclass.");
        } else {
          this.resolveLocal(expr, expr.keyword);
        }
        break;
    }
  }

  /** Tells the interpreter how many scopes out the name lives. Nothing found means it's a global. */
  private resolveLocal(expr: Expr, name: Token): void {
    for (let i = this.scopes.length - 1; i >= 0; i--) {
      if (this.scopes[i].has(name.lexeme)) {
        this.interpreter.resolve(expr, this.scopes.length - 1 - i);
        return;
      }
    }
  }

  private innermost(): Map<string, boolean> {
    return this.scopes[this.scopes.length - 1];
  }

  private beginScope(): void {
    this.scopes.push(new Map());
  }

  private endScope(): void {
    this.scopes.pop();
  }

  /** Declared but not ready yet, so its own initializer can't read it. */
  private declareName(name: Token): void {
    if (this.scopes.length === 0) {
      return;
    }
    const scope = this.innermost();
    if (scope.has(name.lexeme)) {
      this.reporter.errorAt(name, "Already a variable with this name in this scope.");
    }
    scope.set(name.lexeme, false);
  }

  private defineName(name: Token): void {
    if (this.scopes.length > 0) {
      this.innermost().set(name.lexeme, true);
    }
  }
}
