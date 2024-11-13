import { Environment } from "./environment.js";
import { plain } from "./numbers.js";
import {
  LoxCallable, LoxClass, LoxFunction, LoxInstance, NativeFunction, ReturnSignal, RuntimeError,
} from "./runtime.js";

/** Only false and nil are falsey. Everything else, including 0 and "", is true. */
function isTruthy(value) {
  return value !== null && value !== false;
}

/** nil == nil; different types never equal; numbers by IEEE ==; strings by content; objects by identity. */
function isEqual(a, b) {
  return a === b;
}

function checkNumber(operator, operand, message) {
  if (typeof operand === "number") return operand;
  throw new RuntimeError(operator, message);
}

export function stringify(value) {
  if (value === null) return "nil";
  if (typeof value === "number") return plain(value);
  return String(value);
}

export class Interpreter {
  constructor(out) {
    this.out = out;
    this.globals = new Environment();
    this.environment = this.globals;
    // Keyed by node object, so two identical-looking "a" expressions in different scopes stay distinct.
    this.localDepths = new Map();
    this.globals.define("clock", new NativeFunction(0, () => Date.now() / 1000));
  }

  execute(program) {
    for (const statement of program) statement.accept(this);
  }

  /** Called by the resolver for every variable that isn't a global. */
  resolve(expr, depth) {
    this.localDepths.set(expr, depth);
  }

  evaluate(expr) {
    return expr.accept(this);
  }

  visitExpressionStmt(stmt) {
    this.evaluate(stmt.expression);
  }

  visitPrintStmt(stmt) {
    this.out.println(stringify(this.evaluate(stmt.expression)));
  }

  visitVarStmt(stmt) {
    const value = stmt.initializer === null ? null : this.evaluate(stmt.initializer);
    this.environment.define(stmt.name.lexeme, value);
  }

  visitBlockStmt(stmt) {
    this.executeBlock(stmt.statements, new Environment(this.environment));
  }

  visitIfStmt(stmt) {
    if (isTruthy(this.evaluate(stmt.condition))) {
      stmt.thenBranch.accept(this);
    } else if (stmt.elseBranch !== null) {
      stmt.elseBranch.accept(this);
    }
  }

  visitWhileStmt(stmt) {
    while (isTruthy(this.evaluate(stmt.condition))) stmt.body.accept(this);
  }

  visitFunctionStmt(stmt) {
    this.environment.define(stmt.name.lexeme, new LoxFunction(stmt, this.environment, false));
  }

  visitReturnStmt(stmt) {
    throw new ReturnSignal(stmt.value === null ? null : this.evaluate(stmt.value));
  }

  executeBlock(statements, scope) {
    const previous = this.environment;
    try {
      this.environment = scope;
      for (const statement of statements) statement.accept(this);
    } finally {
      this.environment = previous; // also on errors and returns, which unwind through here
    }
  }

  visitClassStmt(stmt) {
    let superclass = null;
    if (stmt.superclass !== null) {
      superclass = this.evaluate(stmt.superclass);
      if (!(superclass instanceof LoxClass)) {
        throw new RuntimeError(stmt.superclass.name, "Superclass must be a class.");
      }
    }

    this.environment.define(stmt.name.lexeme, null);
    if (superclass !== null) {
      // Matches the extra scope the resolver made, so "super" sits where it expects.
      this.environment = new Environment(this.environment);
      this.environment.define("super", superclass);
    }

    const methods = new Map();
    for (const method of stmt.methods) {
      const isInitializer = method.name.lexeme === "init";
      methods.set(method.name.lexeme, new LoxFunction(method, this.environment, isInitializer));
    }
    const klass = new LoxClass(stmt.name.lexeme, superclass, methods);

    if (superclass !== null) this.environment = this.environment.enclosing;
    this.environment.assign(stmt.name, klass);
  }

  visitLiteral(expr) {
    return expr.value;
  }

  visitGrouping(expr) {
    return this.evaluate(expr.expression);
  }

  visitUnary(expr) {
    const right = this.evaluate(expr.right);
    if (expr.operator.type === "BANG") return !isTruthy(right);
    return -checkNumber(expr.operator, right, "Operand must be a number.");
  }

  visitBinary(expr) {
    const left = this.evaluate(expr.left);
    const right = this.evaluate(expr.right);
    const operator = expr.operator;

    switch (operator.type) {
      case "PLUS":
        if (typeof left === "number" && typeof right === "number") return left + right;
        if (typeof left === "string" && typeof right === "string") return left + right;
        throw new RuntimeError(operator, "Operands must be two numbers or two strings.");
      case "EQUAL_EQUAL":
        return isEqual(left, right);
      case "BANG_EQUAL":
        return !isEqual(left, right);
      default:
        break; // everything else needs two numbers, checked below
    }

    const a = checkNumber(operator, left, "Operands must be numbers.");
    const b = checkNumber(operator, right, "Operands must be numbers.");
    switch (operator.type) {
      case "MINUS": return a - b;
      case "STAR": return a * b;
      case "SLASH": return a / b; // dividing by zero gives infinity, as with any double
      case "GREATER": return a > b;
      case "GREATER_EQUAL": return a >= b;
      case "LESS": return a < b;
      case "LESS_EQUAL": return a <= b;
      default: throw new Error("unexpected binary operator " + operator.lexeme);
    }
  }

  visitLogical(expr) {
    // Short-circuits, and hands back the operand itself rather than true or false.
    const left = this.evaluate(expr.left);
    const isOr = expr.operator.type === "OR";
    if (isOr === isTruthy(left)) return left;
    return this.evaluate(expr.right);
  }

  visitVariable(expr) {
    return this.lookUp(expr.name, expr);
  }

  visitAssign(expr) {
    const value = this.evaluate(expr.value);
    const depth = this.localDepths.get(expr);
    if (depth !== undefined) {
      this.environment.assignAt(depth, expr.name, value);
    } else {
      this.globals.assign(expr.name, value);
    }
    return value;
  }

  visitCall(expr) {
    const callee = this.evaluate(expr.callee);
    const args = expr.args.map((argument) => this.evaluate(argument));

    if (!(callee instanceof LoxCallable)) {
      throw new RuntimeError(expr.paren, "Can only call functions and classes.");
    }
    if (args.length !== callee.arity()) {
      throw new RuntimeError(expr.paren, `Expected ${callee.arity()} arguments but got ${args.length}.`);
    }
    return callee.call(this, args);
  }

  visitGet(expr) {
    const object = this.evaluate(expr.object);
    if (object instanceof LoxInstance) return object.get(expr.name);
    throw new RuntimeError(expr.name, "Only instances have properties.");
  }

  visitSet(expr) {
    const object = this.evaluate(expr.object);
    if (!(object instanceof LoxInstance)) {
      throw new RuntimeError(expr.name, "Only instances have fields.");
    }
    const value = this.evaluate(expr.value);
    object.set(expr.name, value);
    return value;
  }

  visitThis(expr) {
    return this.lookUp(expr.keyword, expr);
  }

  visitSuper(expr) {
    const depth = this.localDepths.get(expr);
    const superclass = this.environment.getAt(depth, "super");
    // "this" always lives one scope inside the scope that holds "super".
    const instance = this.environment.getAt(depth - 1, "this");
    const method = superclass.findMethod(expr.method.lexeme);
    if (method === null) {
      throw new RuntimeError(expr.method, `Undefined property '${expr.method.lexeme}'.`);
    }
    return method.bind(instance);
  }

  lookUp(name, expr) {
    const depth = this.localDepths.get(expr);
    return depth !== undefined ? this.environment.getAt(depth, name.lexeme) : this.globals.get(name);
  }
}
