package codecrafters_interpreter

// Lisp style for the parse command: (* (- 1.0) (group 2.0))
object AstPrinter:
  def print(expr: Expr): String = expr match
    case Expr.Binary(left, operator, right) => wrap(operator.lexeme, left, right)
    case Expr.Logical(left, operator, right) => wrap(operator.lexeme, left, right)
    case Expr.Grouping(expression) => wrap("group", expression)
    case Expr.Unary(operator, right) => wrap(operator.lexeme, right)
    case Expr.Literal(value) => literalText(value)
    case Expr.Variable(name) => name.lexeme
    case Expr.Assign(name, value) => wrap("= " + name.lexeme, value)
    case Expr.Call(callee, _, arguments) =>
      "(call " + print(callee) + arguments.map(argument => " " + print(argument)).mkString + ")"
    case Expr.Get(obj, name) => s"(. ${print(obj)} ${name.lexeme})"
    case Expr.Set(obj, name, value) => s"(= ${print(obj)} ${name.lexeme} ${print(value)})"
    case Expr.This(_) => "this"
    case Expr.Super(_, method) => s"(super ${method.lexeme})"

  private def literalText(value: Any): String = value match
    case number: Double => Numbers.literal(number)
    case null => "nil"
    case other => other.toString

  private def wrap(name: String, parts: Expr*): String =
    parts.map(part => " " + print(part)).mkString("(" + name, "", ")")
