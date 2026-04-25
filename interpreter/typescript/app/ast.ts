import type { Token } from "./token.ts";

/**
 * Syntax tree nodes as discriminated unions. Every node is its own object,
 * so the resolver can key its depth map by node identity.
 */
export type LiteralValue = number | string | boolean | null;

export interface VariableExpr {
  readonly kind: "Variable";
  readonly name: Token;
}

export type Expr =
  | { readonly kind: "Assign"; readonly name: Token; readonly value: Expr }
  | { readonly kind: "Binary"; readonly left: Expr; readonly operator: Token; readonly right: Expr }
  | { readonly kind: "Call"; readonly callee: Expr; readonly paren: Token; readonly args: Expr[] }
  | { readonly kind: "Get"; readonly object: Expr; readonly name: Token }
  | { readonly kind: "Grouping"; readonly expression: Expr }
  | { readonly kind: "Literal"; readonly value: LiteralValue }
  | { readonly kind: "Logical"; readonly left: Expr; readonly operator: Token; readonly right: Expr }
  | { readonly kind: "Set"; readonly object: Expr; readonly name: Token; readonly value: Expr }
  | { readonly kind: "Super"; readonly keyword: Token; readonly method: Token }
  | { readonly kind: "This"; readonly keyword: Token }
  | { readonly kind: "Unary"; readonly operator: Token; readonly right: Expr }
  | VariableExpr;

export interface FunctionStmt {
  readonly kind: "Function";
  readonly name: Token;
  readonly params: Token[];
  readonly body: Stmt[];
}

export type Stmt =
  | { readonly kind: "Block"; readonly statements: Stmt[] }
  // superclass is null when the class doesn't extend anything.
  | { readonly kind: "Class"; readonly name: Token; readonly superclass: VariableExpr | null; readonly methods: FunctionStmt[] }
  | { readonly kind: "Expression"; readonly expression: Expr }
  | FunctionStmt
  | { readonly kind: "If"; readonly condition: Expr; readonly thenBranch: Stmt; readonly elseBranch: Stmt | null }
  | { readonly kind: "Print"; readonly expression: Expr }
  // value is null for a bare return.
  | { readonly kind: "Return"; readonly keyword: Token; readonly value: Expr | null }
  // initializer is null for var x;
  | { readonly kind: "Var"; readonly name: Token; readonly initializer: Expr | null }
  | { readonly kind: "While"; readonly condition: Expr; readonly body: Stmt };
