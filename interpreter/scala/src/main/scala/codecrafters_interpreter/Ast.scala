package codecrafters_interpreter

// Careful: these are case classes, so two nodes with the same contents are
// equal. That's why the interpreter keys its depth map by identity.
sealed trait Expr

object Expr:
  final case class Assign(name: Token, value: Expr) extends Expr
  final case class Binary(left: Expr, operator: Token, right: Expr) extends Expr
  final case class Call(callee: Expr, paren: Token, arguments: List[Expr]) extends Expr
  final case class Get(obj: Expr, name: Token) extends Expr
  final case class Grouping(expression: Expr) extends Expr
  // Double, String, Boolean, or null for nil.
  final case class Literal(value: Any) extends Expr
  final case class Logical(left: Expr, operator: Token, right: Expr) extends Expr
  final case class Set(obj: Expr, name: Token, value: Expr) extends Expr
  final case class Super(keyword: Token, method: Token) extends Expr
  final case class This(keyword: Token) extends Expr
  final case class Unary(operator: Token, right: Expr) extends Expr
  final case class Variable(name: Token) extends Expr

sealed trait Stmt

object Stmt:
  final case class Block(statements: List[Stmt]) extends Stmt
  final case class Class(name: Token, superclass: Option[Expr.Variable], methods: List[Stmt.Function]) extends Stmt
  final case class Expression(expression: Expr) extends Stmt
  final case class Function(name: Token, params: List[Token], body: List[Stmt]) extends Stmt
  final case class If(condition: Expr, thenBranch: Stmt, elseBranch: Option[Stmt]) extends Stmt
  final case class Print(expression: Expr) extends Stmt
  final case class Return(keyword: Token, value: Option[Expr]) extends Stmt
  final case class Var(name: Token, initializer: Option[Expr]) extends Stmt
  final case class While(condition: Expr, body: Stmt) extends Stmt
