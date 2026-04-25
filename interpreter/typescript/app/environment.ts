import type { Token } from "./token.ts";
import type { Value } from "./values.ts";
import { RuntimeError } from "./runtimeError.ts";

export class Environment {
  readonly enclosing: Environment | null;
  private readonly values = new Map<string, Value>();

  constructor(enclosing: Environment | null = null) {
    this.enclosing = enclosing;
  }

  /** Redefining is fine. At the top level, var a = 1; var a = 2; is allowed. */
  define(name: string, value: Value): void {
    this.values.set(name, value);
  }

  /** Only used for globals. Locals are found by distance, through getAt. */
  get(name: Token): Value {
    if (this.values.has(name.lexeme)) {
      return this.values.get(name.lexeme) as Value;
    }
    if (this.enclosing !== null) {
      return this.enclosing.get(name);
    }
    throw new RuntimeError(name, "Undefined variable '" + name.lexeme + "'.");
  }

  assign(name: Token, value: Value): void {
    if (this.values.has(name.lexeme)) {
      this.values.set(name.lexeme, value);
    } else if (this.enclosing !== null) {
      this.enclosing.assign(name, value);
    } else {
      throw new RuntimeError(name, "Undefined variable '" + name.lexeme + "'.");
    }
  }

  getAt(distance: number, name: string): Value {
    return this.ancestor(distance).values.get(name) ?? null;
  }

  assignAt(distance: number, name: Token, value: Value): void {
    this.ancestor(distance).values.set(name.lexeme, value);
  }

  private ancestor(distance: number): Environment {
    let environment: Environment = this;
    for (let i = 0; i < distance; i++) {
      environment = environment.enclosing as Environment;
    }
    return environment;
  }
}
