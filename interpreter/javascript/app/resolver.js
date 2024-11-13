/**
 * Runs once over the program before it executes. It works out, for every
 * variable use, how many scopes out its declaration lives, so a closure keeps
 * seeing the variable it closed over even if a same-named one appears later.
 * It also catches mistakes like returning from top-level code.
 */
export class Resolver {
  constructor(interpreter, reporter) {
    this.interpreter = interpreter;
    this.reporter = reporter;
    // Each scope maps a name to whether its initializer has finished. Globals aren't tracked. Innermost last.
    this.scopes = [];
    this.currentFunction = "NONE"; // NONE | FUNCTION | METHOD | INITIALIZER
    this.currentClass = "NONE"; // NONE | CLASS | SUBCLASS
  }

  resolve(statements) {
    for (const statement of statements) statement.accept(this);
  }

  resolveExpr(expr) {
    expr.accept(this);
  }

  visitBlockStmt(stmt) {
    this.beginScope();
    this.resolve(stmt.statements);
    this.endScope();
  }

  visitVarStmt(stmt) {
    this.declare(stmt.name);
    if (stmt.initializer !== null) this.resolveExpr(stmt.initializer);
    this.define(stmt.name);
  }

  visitFunctionStmt(stmt) {
    // Defined before the body is resolved, so a function can call itself.
    this.declare(stmt.name);
    this.define(stmt.name);
    this.resolveFunction(stmt, "FUNCTION");
  }

  visitClassStmt(stmt) {
    const enclosingClass = this.currentClass;
    this.currentClass = "CLASS";
    this.declare(stmt.name);
    this.define(stmt.name);

    if (stmt.superclass !== null) {
      if (stmt.name.lexeme === stmt.superclass.name.lexeme) {
        this.reporter.errorAt(stmt.superclass.name, "A class can't inherit from itself.");
      }
      this.currentClass = "SUBCLASS";
      this.resolveExpr(stmt.superclass);
      // Methods of a subclass sit inside an extra scope that holds "super".
      this.beginScope();
      this.peekScope().set("super", true);
    }

    this.beginScope();
    this.peekScope().set("this", true);
    for (const method of stmt.methods) {
      this.resolveFunction(method, method.name.lexeme === "init" ? "INITIALIZER" : "METHOD");
    }
    this.endScope();

    if (stmt.superclass !== null) this.endScope();
    this.currentClass = enclosingClass;
  }

  visitExpressionStmt(stmt) {
    this.resolveExpr(stmt.expression);
  }

  visitIfStmt(stmt) {
    this.resolveExpr(stmt.condition);
    stmt.thenBranch.accept(this);
    if (stmt.elseBranch !== null) stmt.elseBranch.accept(this);
  }

  visitPrintStmt(stmt) {
    this.resolveExpr(stmt.expression);
  }

  visitReturnStmt(stmt) {
    if (this.currentFunction === "NONE") {
      this.reporter.errorAt(stmt.keyword, "Can't return from top-level code.");
    }
    if (stmt.value !== null) {
      if (this.currentFunction === "INITIALIZER") {
        this.reporter.errorAt(stmt.keyword, "Can't return a value from an initializer.");
      }
      this.resolveExpr(stmt.value);
    }
  }

  visitWhileStmt(stmt) {
    this.resolveExpr(stmt.condition);
    stmt.body.accept(this);
  }

  resolveFunction(fn, kind) {
    const enclosingFunction = this.currentFunction;
    this.currentFunction = kind;
    this.beginScope();
    for (const parameter of fn.params) {
      this.declare(parameter);
      this.define(parameter);
    }
    this.resolve(fn.body);
    this.endScope();
    this.currentFunction = enclosingFunction;
  }

  visitVariable(expr) {
    if (this.scopes.length > 0 && this.peekScope().get(expr.name.lexeme) === false) {
      this.reporter.errorAt(expr.name, "Can't read local variable in its own initializer.");
    }
    this.resolveLocal(expr, expr.name);
  }

  visitAssign(expr) {
    this.resolveExpr(expr.value);
    this.resolveLocal(expr, expr.name);
  }

  visitBinary(expr) {
    this.resolveExpr(expr.left);
    this.resolveExpr(expr.right);
  }

  visitLogical(expr) {
    this.resolveExpr(expr.left);
    this.resolveExpr(expr.right);
  }

  visitCall(expr) {
    this.resolveExpr(expr.callee);
    for (const argument of expr.args) this.resolveExpr(argument);
  }

  visitGet(expr) {
    this.resolveExpr(expr.object);
  }

  visitSet(expr) {
    this.resolveExpr(expr.value);
    this.resolveExpr(expr.object);
  }

  visitGrouping(expr) {
    this.resolveExpr(expr.expression);
  }

  visitUnary(expr) {
    this.resolveExpr(expr.right);
  }

  visitLiteral() {}

  visitThis(expr) {
    if (this.currentClass === "NONE") {
      this.reporter.errorAt(expr.keyword, "Can't use 'this' outside of a class.");
    } else {
      this.resolveLocal(expr, expr.keyword);
    }
  }

  visitSuper(expr) {
    if (this.currentClass === "NONE") {
      this.reporter.errorAt(expr.keyword, "Can't use 'super' outside of a class.");
    } else if (this.currentClass !== "SUBCLASS") {
      this.reporter.errorAt(expr.keyword, "Can't use 'super' in a class with no superclass.");
    } else {
      this.resolveLocal(expr, expr.keyword);
    }
  }

  /** Tells the interpreter how many scopes out the name lives. Nothing found means it's a global. */
  resolveLocal(expr, name) {
    for (let i = this.scopes.length - 1; i >= 0; i--) {
      if (this.scopes[i].has(name.lexeme)) {
        this.interpreter.resolve(expr, this.scopes.length - 1 - i);
        return;
      }
    }
  }

  peekScope() {
    return this.scopes[this.scopes.length - 1];
  }

  beginScope() {
    this.scopes.push(new Map());
  }

  endScope() {
    this.scopes.pop();
  }

  /** Declared but not ready yet, so its own initializer can't read it. */
  declare(name) {
    if (this.scopes.length === 0) return;
    const scope = this.peekScope();
    if (scope.has(name.lexeme)) {
      this.reporter.errorAt(name, "Already a variable with this name in this scope.");
    }
    scope.set(name.lexeme, false);
  }

  define(name) {
    if (this.scopes.length > 0) this.peekScope().set(name.lexeme, true);
  }
}
