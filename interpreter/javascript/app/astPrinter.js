import { literal } from "./numbers.js";

/** Prints an expression in Lisp style, like (* (- 1.0) (group 2.0)), for the parse command. */
class AstPrinter {
  print(expr) {
    return expr.accept(this);
  }

  wrap(name, ...parts) {
    return "(" + name + parts.map((part) => " " + this.print(part)).join("") + ")";
  }

  visitBinary(e) { return this.wrap(e.operator.lexeme, e.left, e.right); }
  visitLogical(e) { return this.wrap(e.operator.lexeme, e.left, e.right); }
  visitGrouping(e) { return this.wrap("group", e.expression); }
  visitUnary(e) { return this.wrap(e.operator.lexeme, e.right); }
  visitLiteral(e) {
    if (typeof e.value === "number") return literal(e.value);
    return e.value === null ? "nil" : String(e.value);
  }
  visitVariable(e) { return e.name.lexeme; }
  visitAssign(e) { return this.wrap("= " + e.name.lexeme, e.value); }
  visitCall(e) { return "(call " + this.print(e.callee) + e.args.map((a) => " " + this.print(a)).join("") + ")"; }
  visitGet(e) { return "(. " + this.print(e.object) + " " + e.name.lexeme + ")"; }
  visitSet(e) { return "(= " + this.print(e.object) + " " + e.name.lexeme + " " + this.print(e.value) + ")"; }
  visitThis() { return "this"; }
  visitSuper(e) { return "(super " + e.method.lexeme + ")"; }
}

export function printAst(expr) {
  return new AstPrinter().print(expr);
}
