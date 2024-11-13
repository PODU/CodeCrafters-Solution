/** Runtime values beyond nil/bool/number/string (which are JS null, boolean, number, string). */
import { Environment } from "./environment.js";
import { RuntimeError, ReturnSignal } from "./errors.js";

export { RuntimeError, ReturnSignal };

/** Base for anything that can go before (...): functions, classes, and native functions like clock. */
export class LoxCallable {
  arity() {
    return 0;
  }

  call(_interpreter, _args) {
    return null;
  }
}

export class NativeFunction extends LoxCallable {
  constructor(arity, fn) {
    super();
    this.arityCount = arity;
    this.fn = fn;
  }

  arity() {
    return this.arityCount;
  }

  call(_interpreter, args) {
    return this.fn(...args);
  }

  toString() {
    return "<native fn>";
  }
}

export class LoxFunction extends LoxCallable {
  constructor(declaration, closure, isInitializer) {
    super();
    this.declaration = declaration;
    this.closure = closure;
    this.isInitializer = isInitializer;
  }

  bind(instance) {
    const environment = new Environment(this.closure);
    environment.define("this", instance);
    return new LoxFunction(this.declaration, environment, this.isInitializer);
  }

  arity() {
    return this.declaration.params.length;
  }

  call(interpreter, args) {
    const environment = new Environment(this.closure);
    const params = this.declaration.params;
    for (let i = 0; i < args.length; i++) environment.define(params[i].lexeme, args[i]);

    try {
      interpreter.executeBlock(this.declaration.body, environment);
    } catch (signal) {
      if (!(signal instanceof ReturnSignal)) throw signal;
      // A bare "return;" inside init still hands back the instance.
      return this.isInitializer ? this.closure.getAt(0, "this") : signal.value;
    }
    return this.isInitializer ? this.closure.getAt(0, "this") : null;
  }

  toString() {
    return `<fn ${this.declaration.name.lexeme}>`;
  }
}

export class LoxClass extends LoxCallable {
  constructor(name, superclass, methods) {
    super();
    this.name = name;
    this.superclass = superclass;
    this.methods = methods; // Map of name -> LoxFunction
  }

  findMethod(name) {
    for (let klass = this; klass !== null; klass = klass.superclass) {
      const method = klass.methods.get(name);
      if (method !== undefined) return method;
    }
    return null;
  }

  /** Calling a class makes an instance and runs init, if there is one, with the arguments. */
  call(interpreter, args) {
    const instance = new LoxInstance(this);
    const initializer = this.findMethod("init");
    if (initializer !== null) initializer.bind(instance).call(interpreter, args);
    return instance;
  }

  arity() {
    const initializer = this.findMethod("init");
    return initializer === null ? 0 : initializer.arity();
  }

  toString() {
    return this.name;
  }
}

export class LoxInstance {
  constructor(klass) {
    this.klass = klass;
    this.fields = new Map();
  }

  /** Fields win over methods, so a field can shadow a method of the same name. */
  get(name) {
    if (this.fields.has(name.lexeme)) return this.fields.get(name.lexeme);
    const method = this.klass.findMethod(name.lexeme);
    if (method !== null) return method.bind(this);
    throw new RuntimeError(name, `Undefined property '${name.lexeme}'.`);
  }

  set(name, value) {
    this.fields.set(name.lexeme, value);
  }

  toString() {
    return `${this.klass.name} instance`;
  }
}
