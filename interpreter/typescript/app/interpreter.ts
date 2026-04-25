import type { Expr, Stmt } from "./ast.ts";
import type { Token } from "./token.ts";
import type { Output } from "./output.ts";
import { Environment } from "./environment.ts";
import { RuntimeError } from "./runtimeError.ts";
import { plain } from "./numbers.ts";
import {
  type Value, LoxCallable, LoxClass, LoxFunction, LoxInstance, NativeFunction, ReturnSignal,
} from "./values.ts";

export class Interpreter {
  readonly globals = new Environment();
  private environment: Environment = this.globals;
  private readonly out: Output;

  // Keyed by node identity: two identical "a" expressions can live in different scopes.
  private readonly localDepths = new Map<Expr, number>();

  constructor(out: Output) {
    this.out = out;
    this.globals.define("clock", new NativeFunction(0, () => Date.now() / 1000));
  }

  execute(program: Stmt[]): void {
    for (const statement of program) {
      this.executeStmt(statement);
    }
  }

  /** Called by the resolver for every variable that isn't a global. */
  resolve(expr: Expr, depth: number): void {
    this.localDepths.set(expr, depth);
  }

  private executeStmt(stmt: Stmt): void {
    switch (stmt.kind) {
      case "Expression":
        this.evaluate(stmt.expression);
        break;
      case "Print":
        this.out.println(stringify(this.evaluate(stmt.expression)));
        break;
      case "Var":
        this.environment.define(stmt.name.lexeme, stmt.initializer === null ? null : this.evaluate(stmt.initializer));
        break;
      case "Block":
        this.executeBlock(stmt.statements, new Environment(this.environment));
        break;
      case "If":
        if (isTruthy(this.evaluate(stmt.condition))) {
          this.executeStmt(stmt.thenBranch);
        } else if (stmt.elseBranch !== null) {
          this.executeStmt(stmt.elseBranch);
        }
        break;
      case "While":
        while (isTruthy(this.evaluate(stmt.condition))) {
          this.executeStmt(stmt.body);
        }
        break;
      case "Function":
        this.environment.define(stmt.name.lexeme, new LoxFunction(stmt, this.environment, false));
        break;
      case "Return":
        throw new ReturnSignal(stmt.value === null ? null : this.evaluate(stmt.value));
      case "Class":
        this.defineClass(stmt);
        break;
    }
  }

  executeBlock(statements: Stmt[], scope: Environment): void {
    const previous = this.environment;
    try {
      this.environment = scope;
      for (const statement of statements) {
        this.executeStmt(statement);
      }
    } finally {
      this.environment = previous; // also on errors and returns, which unwind through here
    }
  }

  private defineClass(stmt: Extract<Stmt, { kind: "Class" }>): void {
    let superclass: LoxClass | null = null;
    if (stmt.superclass !== null) {
      const value = this.evaluate(stmt.superclass);
      if (!(value instanceof LoxClass)) {
        throw new RuntimeError(stmt.superclass.name, "Superclass must be a class.");
      }
      superclass = value;
    }

    this.environment.define(stmt.name.lexeme, null);
    if (superclass !== null) {
      // Matches the extra scope the resolver made, so "super" sits where it expects.
      this.environment = new Environment(this.environment);
      this.environment.define("super", superclass);
    }

    const methods = new Map<string, LoxFunction>();
    for (const method of stmt.methods) {
      const isInitializer = method.name.lexeme === "init";
      methods.set(method.name.lexeme, new LoxFunction(method, this.environment, isInitializer));
    }
    const loxClass = new LoxClass(stmt.name.lexeme, superclass, methods);

    if (superclass !== null) {
      this.environment = this.environment.enclosing as Environment;
    }
    this.environment.assign(stmt.name, loxClass);
  }

  evaluate(expr: Expr): Value {
    switch (expr.kind) {
      case "Literal":
        return expr.value;
      case "Grouping":
        return this.evaluate(expr.expression);
      case "Unary": {
        const right = this.evaluate(expr.right);
        if (expr.operator.type === "BANG") {
          return !isTruthy(right);
        }
        return -checkNumber(expr.operator, right, "Operand must be a number.");
      }
      case "Binary":
        return this.binary(expr);
      case "Logical": {
        // Short-circuits, and hands back the operand itself rather than true or false.
        const left = this.evaluate(expr.left);
        const isOr = expr.operator.type === "OR";
        if (isOr === isTruthy(left)) {
          return left;
        }
        return this.evaluate(expr.right);
      }
      case "Variable":
        return this.lookUp(expr.name, expr);
      case "Assign": {
        const value = this.evaluate(expr.value);
        const depth = this.localDepths.get(expr);
        if (depth !== undefined) {
          this.environment.assignAt(depth, expr.name, value);
        } else {
          this.globals.assign(expr.name, value);
        }
        return value;
      }
      case "Call":
        return this.call(expr);
      case "Get": {
        const object = this.evaluate(expr.object);
        if (object instanceof LoxInstance) {
          return object.get(expr.name);
        }
        throw new RuntimeError(expr.name, "Only instances have properties.");
      }
      case "Set": {
        const object = this.evaluate(expr.object);
        if (!(object instanceof LoxInstance)) {
          throw new RuntimeError(expr.name, "Only instances have fields.");
        }
        const value = this.evaluate(expr.value);
        object.set(expr.name, value);
        return value;
      }
      case "This":
        return this.lookUp(expr.keyword, expr);
      case "Super":
        return this.superMethod(expr);
    }
  }

  private binary(expr: Extract<Expr, { kind: "Binary" }>): Value {
    const left = this.evaluate(expr.left);
    const right = this.evaluate(expr.right);
    const operator = expr.operator;

    switch (operator.type) {
      case "PLUS":
        if (typeof left === "number" && typeof right === "number") {
          return left + right;
        }
        if (typeof left === "string" && typeof right === "string") {
          return left + right;
        }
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

  private call(expr: Extract<Expr, { kind: "Call" }>): Value {
    const callee = this.evaluate(expr.callee);
    const args: Value[] = [];
    for (const arg of expr.args) {
      args.push(this.evaluate(arg));
    }

    if (!(callee instanceof LoxCallable)) {
      throw new RuntimeError(expr.paren, "Can only call functions and classes.");
    }
    if (args.length !== callee.arity()) {
      throw new RuntimeError(expr.paren, "Expected " + callee.arity() + " arguments but got " + args.length + ".");
    }
    return callee.call(this, args);
  }

  private superMethod(expr: Extract<Expr, { kind: "Super" }>): Value {
    const depth = this.localDepths.get(expr) as number;
    const superclass = this.environment.getAt(depth, "super") as LoxClass;
    // "this" always lives one scope inside the scope that holds "super".
    const instance = this.environment.getAt(depth - 1, "this") as LoxInstance;
    const method = superclass.findMethod(expr.method.lexeme);
    if (method === null) {
      throw new RuntimeError(expr.method, "Undefined property '" + expr.method.lexeme + "'.");
    }
    return method.bind(instance);
  }

  private lookUp(name: Token, expr: Expr): Value {
    const depth = this.localDepths.get(expr);
    return depth !== undefined ? this.environment.getAt(depth, name.lexeme) : this.globals.get(name);
  }
}

/** Only false and nil are falsey. Everything else, including 0 and "", is true. */
function isTruthy(value: Value): boolean {
  return value !== null && value !== false;
}

/** Different types are never equal; numbers use IEEE ==, so -0 == 0 and NaN != NaN; objects by identity. */
function isEqual(a: Value, b: Value): boolean {
  return a === b;
}

function checkNumber(operator: Token, operand: Value, message: string): number {
  if (typeof operand === "number") {
    return operand;
  }
  throw new RuntimeError(operator, message);
}

export function stringify(value: Value): string {
  if (value === null) {
    return "nil";
  }
  if (typeof value === "number") {
    return plain(value);
  }
  return String(value);
}
