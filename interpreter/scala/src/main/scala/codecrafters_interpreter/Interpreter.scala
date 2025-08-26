package codecrafters_interpreter

import java.io.PrintStream
import java.util.IdentityHashMap

// Lox values: null (nil), Boolean, Double, String, LoxCallable and LoxInstance.
final class Interpreter(out: PrintStream):
  val globals: Environment = new Environment(None)
  private var environment: Environment = globals

  // Keyed by node identity, not equality: two identical "a" expressions on the
  // same line are equal case classes, but they can live in different scopes.
  private val localDepths = new IdentityHashMap[Expr, Integer]()

  globals.define("clock", new NativeFunction(0, _ => System.currentTimeMillis() / 1000.0))

  def execute(program: List[Stmt]): Unit = program.foreach(executeStmt)

  def resolve(expr: Expr, depth: Int): Unit = localDepths.put(expr, Integer.valueOf(depth))

  private def executeStmt(stmt: Stmt): Unit = stmt match
    case Stmt.Expression(expression) => evaluate(expression)
    case Stmt.Print(expression) => out.print(Interpreter.stringify(evaluate(expression)) + "\n")
    case Stmt.Var(name, initializer) => environment.define(name.lexeme, evaluateOption(initializer))
    case Stmt.Block(statements) => executeBlock(statements, new Environment(Some(environment)))
    case Stmt.If(condition, thenBranch, elseBranch) =>
      if isTruthy(evaluate(condition)) then executeStmt(thenBranch)
      else elseBranch.foreach(executeStmt)
    case Stmt.While(condition, body) =>
      while isTruthy(evaluate(condition)) do executeStmt(body)
    case function: Stmt.Function =>
      environment.define(function.name.lexeme, new LoxFunction(function, environment, false))
    case Stmt.Return(_, value) => throw new ReturnSignal(evaluateOption(value))
    case classStmt: Stmt.Class => defineClass(classStmt)

  def executeBlock(statements: List[Stmt], scope: Environment): Unit =
    val previous = environment
    try
      environment = scope
      statements.foreach(executeStmt)
    finally environment = previous // also on errors and returns, which unwind through here

  private def defineClass(classStmt: Stmt.Class): Unit =
    val superclass: Option[LoxClass] = classStmt.superclass.map { variable =>
      evaluate(variable) match
        case loxClass: LoxClass => loxClass
        case _ => throw new RuntimeError(variable.name, "Superclass must be a class.")
    }

    environment.define(classStmt.name.lexeme, null)
    superclass.foreach { parent =>
      // Matches the extra scope the resolver made, so "super" sits where it expects.
      environment = new Environment(Some(environment))
      environment.define("super", parent)
    }

    val methods: Map[String, LoxFunction] = classStmt.methods.map { method =>
      val isInitializer = method.name.lexeme == "init"
      method.name.lexeme -> new LoxFunction(method, environment, isInitializer)
    }.toMap
    val loxClass = new LoxClass(classStmt.name.lexeme, superclass, methods)

    if superclass.isDefined then
      environment = environment.enclosing.getOrElse(throw new IllegalStateException("missing class scope"))
    environment.assign(classStmt.name, loxClass)

  def evaluate(expr: Expr): Any = expr match
    case Expr.Literal(value) => value
    case Expr.Grouping(expression) => evaluate(expression)
    case unary: Expr.Unary => evaluateUnary(unary)
    case binary: Expr.Binary => evaluateBinary(binary)
    case Expr.Logical(left, operator, right) =>
      // Short-circuits and returns the operand itself, not a boolean.
      val lhs = evaluate(left)
      val isOr = operator.tpe == TokenType.OR
      if isOr == isTruthy(lhs) then lhs else evaluate(right)
    case Expr.Variable(name) => lookUp(name, expr)
    case Expr.Assign(name, valueExpr) =>
      val value = evaluate(valueExpr)
      depthOf(expr) match
        case Some(depth) => environment.assignAt(depth, name, value)
        case None => globals.assign(name, value)
      value
    case call: Expr.Call => evaluateCall(call)
    case Expr.Get(obj, name) =>
      evaluate(obj) match
        case instance: LoxInstance => instance.get(name)
        case _ => throw new RuntimeError(name, "Only instances have properties.")
    case Expr.Set(obj, name, valueExpr) =>
      // The object is checked before the value is evaluated.
      evaluate(obj) match
        case instance: LoxInstance =>
          val value = evaluate(valueExpr)
          instance.set(name, value)
          value
        case _ => throw new RuntimeError(name, "Only instances have fields.")
    case Expr.This(keyword) => lookUp(keyword, expr)
    case superExpr: Expr.Super => superMethod(superExpr)

  private def evaluateOption(expr: Option[Expr]): Any = expr match
    case Some(e) => evaluate(e)
    case None => null

  private def evaluateUnary(unary: Expr.Unary): Any =
    val right = evaluate(unary.right)
    if unary.operator.tpe == TokenType.BANG then !isTruthy(right)
    else -number(unary.operator, right, "Operand must be a number.")

  private def evaluateBinary(binary: Expr.Binary): Any =
    val left = evaluate(binary.left)
    val right = evaluate(binary.right)
    val operator = binary.operator

    operator.tpe match
      case TokenType.PLUS =>
        (left, right) match
          case (a: Double, b: Double) => a + b
          case (a: String, b: String) => a + b
          case _ => throw new RuntimeError(operator, "Operands must be two numbers or two strings.")
      case TokenType.EQUAL_EQUAL => isEqual(left, right)
      case TokenType.BANG_EQUAL => !isEqual(left, right)
      case _ =>
        val a = number(operator, left, "Operands must be numbers.")
        val b = number(operator, right, "Operands must be numbers.")
        operator.tpe match
          case TokenType.MINUS => a - b
          case TokenType.STAR => a * b
          case TokenType.SLASH => a / b // dividing by zero gives infinity, as with any double
          case TokenType.GREATER => a > b
          case TokenType.GREATER_EQUAL => a >= b
          case TokenType.LESS => a < b
          case TokenType.LESS_EQUAL => a <= b
          case other => throw new IllegalStateException(s"unexpected binary operator $other")

  private def evaluateCall(call: Expr.Call): Any =
    val callee = evaluate(call.callee)
    val arguments = call.arguments.map(evaluate)

    callee match
      case function: LoxCallable =>
        if arguments.size != function.arity then
          throw new RuntimeError(call.paren, s"Expected ${function.arity} arguments but got ${arguments.size}.")
        function.call(this, arguments)
      case _ => throw new RuntimeError(call.paren, "Can only call functions and classes.")

  private def superMethod(superExpr: Expr.Super): Any =
    val depth = depthOf(superExpr).getOrElse(throw new IllegalStateException("unresolved 'super'"))
    val superclass = environment.getAt(depth, "super").asInstanceOf[LoxClass]
    // "this" always lives one scope inside the scope that holds "super".
    val instance = environment.getAt(depth - 1, "this").asInstanceOf[LoxInstance]
    superclass.findMethod(superExpr.method.lexeme) match
      case Some(method) => method.bind(instance)
      case None =>
        throw new RuntimeError(superExpr.method, s"Undefined property '${superExpr.method.lexeme}'.")

  private def lookUp(name: Token, expr: Expr): Any = depthOf(expr) match
    case Some(depth) => environment.getAt(depth, name.lexeme)
    case None => globals.get(name)

  private def depthOf(expr: Expr): Option[Int] = Option(localDepths.get(expr)).map(_.intValue)

  // Only false and nil are falsey; 0 and "" are truthy.
  private def isTruthy(value: Any): Boolean = value match
    case null => false
    case bool: Boolean => bool
    case _ => true

  private def isEqual(a: Any, b: Any): Boolean = (a, b) match
    case (null, _) => b == null
    // Compare numbers as doubles, so -0 == 0 and NaN != NaN as IEEE 754 says.
    case (x: Double, y: Double) => x == y
    case _ => a.equals(b)

  private def number(operator: Token, operand: Any, message: String): Double = operand match
    case value: Double => value
    case _ => throw new RuntimeError(operator, message)

object Interpreter:
  def stringify(value: Any): String = value match
    case null => "nil"
    case number: Double => Numbers.plain(number)
    case other => other.toString
