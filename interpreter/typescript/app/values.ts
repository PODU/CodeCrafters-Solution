import type { FunctionStmt } from "./ast.ts";
import type { Token } from "./token.ts";
import type { Interpreter } from "./interpreter.ts";
import { Environment } from "./environment.ts";
import { RuntimeError } from "./runtimeError.ts";

/** Every value a Lox program can hold. nil is null. */
export type Value = null | boolean | number | string | LoxCallable | LoxInstance;

/** Anything that can go before (...): functions, classes, and native functions like clock. */
export abstract class LoxCallable {
  abstract arity(): number;

  abstract call(interpreter: Interpreter, args: Value[]): Value;

  abstract toString(): string;
}

export class NativeFunction extends LoxCallable {
  private readonly argCount: number;
  private readonly body: (args: Value[]) => Value;

  constructor(argCount: number, body: (args: Value[]) => Value) {
    super();
    this.argCount = argCount;
    this.body = body;
  }

  arity(): number {
    return this.argCount;
  }

  call(_interpreter: Interpreter, args: Value[]): Value {
    return this.body(args);
  }

  toString(): string {
    return "<native fn>";
  }
}

/** Unwinds out of a function body when a return statement runs. */
export class ReturnSignal {
  readonly value: Value;

  constructor(value: Value) {
    this.value = value;
  }
}

export class LoxFunction extends LoxCallable {
  private readonly declaration: FunctionStmt;
  private readonly closure: Environment;
  private readonly isInitializer: boolean;

  constructor(declaration: FunctionStmt, closure: Environment, isInitializer: boolean) {
    super();
    this.declaration = declaration;
    this.closure = closure;
    this.isInitializer = isInitializer;
  }

  /** A copy of this method with "this" pointing at the given instance. */
  bind(instance: LoxInstance): LoxFunction {
    const environment = new Environment(this.closure);
    environment.define("this", instance);
    return new LoxFunction(this.declaration, environment, this.isInitializer);
  }

  arity(): number {
    return this.declaration.params.length;
  }

  call(interpreter: Interpreter, args: Value[]): Value {
    const environment = new Environment(this.closure);
    this.declaration.params.forEach((param, i) => environment.define(param.lexeme, args[i]));

    try {
      interpreter.executeBlock(this.declaration.body, environment);
    } catch (signal) {
      if (!(signal instanceof ReturnSignal)) {
        throw signal;
      }
      // A bare "return;" inside init still hands back the instance.
      return this.isInitializer ? this.closure.getAt(0, "this") : signal.value;
    }
    return this.isInitializer ? this.closure.getAt(0, "this") : null;
  }

  toString(): string {
    return "<fn " + this.declaration.name.lexeme + ">";
  }
}

export class LoxClass extends LoxCallable {
  readonly name: string;
  private readonly superclass: LoxClass | null;
  private readonly methods: Map<string, LoxFunction>;

  constructor(name: string, superclass: LoxClass | null, methods: Map<string, LoxFunction>) {
    super();
    this.name = name;
    this.superclass = superclass;
    this.methods = methods;
  }

  /** Looks in this class first, then up the chain of superclasses. */
  findMethod(name: string): LoxFunction | null {
    const method = this.methods.get(name);
    if (method !== undefined) {
      return method;
    }
    return this.superclass === null ? null : this.superclass.findMethod(name);
  }

  /** Calling a class makes an instance and runs init, if there is one, with the arguments. */
  call(interpreter: Interpreter, args: Value[]): Value {
    const instance = new LoxInstance(this);
    const initializer = this.findMethod("init");
    if (initializer !== null) {
      initializer.bind(instance).call(interpreter, args);
    }
    return instance;
  }

  arity(): number {
    const initializer = this.findMethod("init");
    return initializer === null ? 0 : initializer.arity();
  }

  toString(): string {
    return this.name;
  }
}

export class LoxInstance {
  private readonly loxClass: LoxClass;
  private readonly fields = new Map<string, Value>();

  constructor(loxClass: LoxClass) {
    this.loxClass = loxClass;
  }

  /** Fields win over methods, so a field can shadow a method of the same name. */
  get(name: Token): Value {
    if (this.fields.has(name.lexeme)) {
      return this.fields.get(name.lexeme) as Value;
    }
    const method = this.loxClass.findMethod(name.lexeme);
    if (method !== null) {
      return method.bind(this);
    }
    throw new RuntimeError(name, "Undefined property '" + name.lexeme + "'.");
  }

  set(name: Token, value: Value): void {
    this.fields.set(name.lexeme, value);
  }

  toString(): string {
    return this.loxClass.name + " instance";
  }
}
