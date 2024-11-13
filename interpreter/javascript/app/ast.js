/**
 * Syntax tree nodes. Each has accept(visitor), which calls visitor.visit<Name>(this).
 * The resolver keys its depth map by node object, so two identical-looking nodes stay distinct.
 */

export class Assign {
  constructor(name, value) { this.name = name; this.value = value; }
  accept(v) { return v.visitAssign(this); }
}

export class Binary {
  constructor(left, operator, right) { this.left = left; this.operator = operator; this.right = right; }
  accept(v) { return v.visitBinary(this); }
}

export class Call {
  constructor(callee, paren, args) { this.callee = callee; this.paren = paren; this.args = args; }
  accept(v) { return v.visitCall(this); }
}

export class Get {
  constructor(object, name) { this.object = object; this.name = name; }
  accept(v) { return v.visitGet(this); }
}

export class Grouping {
  constructor(expression) { this.expression = expression; }
  accept(v) { return v.visitGrouping(this); }
}

export class Literal {
  constructor(value) { this.value = value; }
  accept(v) { return v.visitLiteral(this); }
}

export class Logical {
  constructor(left, operator, right) { this.left = left; this.operator = operator; this.right = right; }
  accept(v) { return v.visitLogical(this); }
}

export class SetExpr {
  constructor(object, name, value) { this.object = object; this.name = name; this.value = value; }
  accept(v) { return v.visitSet(this); }
}

export class Super {
  constructor(keyword, method) { this.keyword = keyword; this.method = method; }
  accept(v) { return v.visitSuper(this); }
}

export class This {
  constructor(keyword) { this.keyword = keyword; }
  accept(v) { return v.visitThis(this); }
}

export class Unary {
  constructor(operator, right) { this.operator = operator; this.right = right; }
  accept(v) { return v.visitUnary(this); }
}

export class Variable {
  constructor(name) { this.name = name; }
  accept(v) { return v.visitVariable(this); }
}

export class Block {
  constructor(statements) { this.statements = statements; }
  accept(v) { return v.visitBlockStmt(this); }
}

/** superclass is a Variable, or null when the class doesn't extend anything. */
export class ClassStmt {
  constructor(name, superclass, methods) { this.name = name; this.superclass = superclass; this.methods = methods; }
  accept(v) { return v.visitClassStmt(this); }
}

export class ExpressionStmt {
  constructor(expression) { this.expression = expression; }
  accept(v) { return v.visitExpressionStmt(this); }
}

export class FunctionStmt {
  constructor(name, params, body) { this.name = name; this.params = params; this.body = body; }
  accept(v) { return v.visitFunctionStmt(this); }
}

/** elseBranch is null when there's no else. */
export class If {
  constructor(condition, thenBranch, elseBranch) {
    this.condition = condition; this.thenBranch = thenBranch; this.elseBranch = elseBranch;
  }
  accept(v) { return v.visitIfStmt(this); }
}

export class Print {
  constructor(expression) { this.expression = expression; }
  accept(v) { return v.visitPrintStmt(this); }
}

/** value is null for a bare return. */
export class Return {
  constructor(keyword, value) { this.keyword = keyword; this.value = value; }
  accept(v) { return v.visitReturnStmt(this); }
}

/** initializer is null for var x; */
export class Var {
  constructor(name, initializer) { this.name = name; this.initializer = initializer; }
  accept(v) { return v.visitVarStmt(this); }
}

export class While {
  constructor(condition, body) { this.condition = condition; this.body = body; }
  accept(v) { return v.visitWhileStmt(this); }
}
