import type { Expr } from "./ast.ts";
import { literal } from "./numbers.ts";

/** Prints an expression in Lisp style, like (* (- 1.0) (group 2.0)), for the parse command. */
export function printAst(expr: Expr): string {
  switch (expr.kind) {
    case "Binary":
    case "Logical":
      return wrap(expr.operator.lexeme, expr.left, expr.right);
    case "Grouping":
      return wrap("group", expr.expression);
    case "Unary":
      return wrap(expr.operator.lexeme, expr.right);
    case "Literal":
      if (typeof expr.value === "number") {
        return literal(expr.value);
      }
      return expr.value === null ? "nil" : String(expr.value);
    case "Variable":
      return expr.name.lexeme;
    case "Assign":
      return wrap("= " + expr.name.lexeme, expr.value);
    case "Call":
      return wrap("call " + printAst(expr.callee), ...expr.args);
    case "Get":
      return "(. " + printAst(expr.object) + " " + expr.name.lexeme + ")";
    case "Set":
      return "(= " + printAst(expr.object) + " " + expr.name.lexeme + " " + printAst(expr.value) + ")";
    case "This":
      return "this";
    case "Super":
      return "(super " + expr.method.lexeme + ")";
  }
}

function wrap(name: string, ...parts: Expr[]): string {
  return "(" + name + parts.map((part) => " " + printAst(part)).join("") + ")";
}
