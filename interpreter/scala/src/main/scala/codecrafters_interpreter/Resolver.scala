package codecrafters_interpreter

import scala.collection.mutable

// Static pass before execution: records how many scopes out each variable use
// resolves, so closures keep seeing what they closed over even if a same-named
// variable shows up later. Also catches things like top-level return.
final class Resolver(interpreter: Interpreter, reporter: Reporter):
  import Resolver.{ClassKind, FunctionKind}

  // Innermost first; name -> initializer finished. Globals aren't tracked.
  private var scopes: List[mutable.HashMap[String, Boolean]] = Nil
  private var currentFunction: FunctionKind = FunctionKind.NoFunction
  private var currentClass: ClassKind = ClassKind.NoClass

  def resolve(statements: List[Stmt]): Unit = statements.foreach(resolveStmt)

  private def resolveStmt(stmt: Stmt): Unit = stmt match
    case Stmt.Block(statements) =>
      beginScope()
      resolve(statements)
      endScope()
    case Stmt.Var(name, initializer) =>
      declare(name)
      initializer.foreach(resolveExpr)
      define(name)
    case function: Stmt.Function =>
      // Defined before the body is resolved, so a function can call itself.
      declare(function.name)
      define(function.name)
      resolveFunction(function, FunctionKind.PlainFunction)
    case classStmt: Stmt.Class => resolveClass(classStmt)
    case Stmt.Expression(expression) => resolveExpr(expression)
    case Stmt.If(condition, thenBranch, elseBranch) =>
      resolveExpr(condition)
      resolveStmt(thenBranch)
      elseBranch.foreach(resolveStmt)
    case Stmt.Print(expression) => resolveExpr(expression)
    case Stmt.Return(keyword, value) =>
      if currentFunction == FunctionKind.NoFunction then
        reporter.error(keyword, "Can't return from top-level code.")
      value.foreach { returned =>
        if currentFunction == FunctionKind.Initializer then
          reporter.error(keyword, "Can't return a value from an initializer.")
        resolveExpr(returned)
      }
    case Stmt.While(condition, body) =>
      resolveExpr(condition)
      resolveStmt(body)

  private def resolveClass(classStmt: Stmt.Class): Unit =
    val enclosingClass = currentClass
    currentClass = ClassKind.PlainClass
    declare(classStmt.name)
    define(classStmt.name)

    classStmt.superclass.foreach { superclass =>
      if classStmt.name.lexeme == superclass.name.lexeme then
        reporter.error(superclass.name, "A class can't inherit from itself.")
      currentClass = ClassKind.Subclass
      resolveExpr(superclass)
      // Methods of a subclass sit inside an extra scope that holds "super".
      beginScope()
      scopes.head.update("super", true)
    }

    beginScope()
    scopes.head.update("this", true)
    for method <- classStmt.methods do
      val kind = if method.name.lexeme == "init" then FunctionKind.Initializer else FunctionKind.Method
      resolveFunction(method, kind)
    endScope()

    if classStmt.superclass.isDefined then endScope()
    currentClass = enclosingClass

  private def resolveFunction(function: Stmt.Function, kind: FunctionKind): Unit =
    val enclosingFunction = currentFunction
    currentFunction = kind
    beginScope()
    for parameter <- function.params do
      declare(parameter)
      define(parameter)
    resolve(function.body)
    endScope()
    currentFunction = enclosingFunction

  private def resolveExpr(expr: Expr): Unit = expr match
    case Expr.Variable(name) =>
      if scopes.nonEmpty && scopes.head.get(name.lexeme).contains(false) then
        reporter.error(name, "Can't read local variable in its own initializer.")
      resolveLocal(expr, name)
    case Expr.Assign(name, value) =>
      resolveExpr(value)
      resolveLocal(expr, name)
    case Expr.Binary(left, _, right) =>
      resolveExpr(left)
      resolveExpr(right)
    case Expr.Logical(left, _, right) =>
      resolveExpr(left)
      resolveExpr(right)
    case Expr.Call(callee, _, arguments) =>
      resolveExpr(callee)
      arguments.foreach(resolveExpr)
    case Expr.Get(obj, _) => resolveExpr(obj)
    case Expr.Set(obj, _, value) =>
      resolveExpr(value)
      resolveExpr(obj)
    case Expr.Grouping(expression) => resolveExpr(expression)
    case Expr.Unary(_, right) => resolveExpr(right)
    case Expr.Literal(_) => ()
    case Expr.This(keyword) =>
      if currentClass == ClassKind.NoClass then
        reporter.error(keyword, "Can't use 'this' outside of a class.")
      else resolveLocal(expr, keyword)
    case Expr.Super(keyword, _) =>
      if currentClass == ClassKind.NoClass then
        reporter.error(keyword, "Can't use 'super' outside of a class.")
      else if currentClass != ClassKind.Subclass then
        reporter.error(keyword, "Can't use 'super' in a class with no superclass.")
      else resolveLocal(expr, keyword)

  // Not found means global.
  private def resolveLocal(expr: Expr, name: Token): Unit =
    val depth = scopes.indexWhere(_.contains(name.lexeme))
    if depth >= 0 then interpreter.resolve(expr, depth)

  private def beginScope(): Unit = scopes = mutable.HashMap.empty[String, Boolean] :: scopes

  private def endScope(): Unit = scopes = scopes.tail

  // Declared but not ready, so its own initializer can't read it.
  private def declare(name: Token): Unit =
    scopes.headOption.foreach { scope =>
      if scope.contains(name.lexeme) then
        reporter.error(name, "Already a variable with this name in this scope.")
      scope(name.lexeme) = false
    }

  private def define(name: Token): Unit =
    scopes.headOption.foreach(scope => scope(name.lexeme) = true)

object Resolver:
  enum FunctionKind:
    case NoFunction, PlainFunction, Method, Initializer

  enum ClassKind:
    case NoClass, PlainClass, Subclass
