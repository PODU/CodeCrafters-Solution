import { RuntimeError } from "./errors.js";

export class Environment {
  constructor(enclosing = null) {
    this.enclosing = enclosing;
    this.values = new Map();
  }

  /** Redefining is fine. At the top level, var a = 1; var a = 2; is allowed. */
  define(name, value) {
    this.values.set(name, value);
  }

  /** Only used for globals. Locals are found by distance, through getAt. */
  get(name) {
    for (let env = this; env !== null; env = env.enclosing) {
      if (env.values.has(name.lexeme)) return env.values.get(name.lexeme);
    }
    throw new RuntimeError(name, `Undefined variable '${name.lexeme}'.`);
  }

  assign(name, value) {
    for (let env = this; env !== null; env = env.enclosing) {
      if (env.values.has(name.lexeme)) {
        env.values.set(name.lexeme, value);
        return;
      }
    }
    throw new RuntimeError(name, `Undefined variable '${name.lexeme}'.`);
  }

  getAt(distance, name) {
    return this.ancestor(distance).values.get(name);
  }

  assignAt(distance, name, value) {
    this.ancestor(distance).values.set(name.lexeme, value);
  }

  ancestor(distance) {
    let env = this;
    for (let i = 0; i < distance; i++) env = env.enclosing;
    return env;
  }
}
