package codecrafters_interpreter

import scala.collection.mutable.ListBuffer
import scala.util.control.NoStackTrace

import TokenType.*

// Recursive descent. After an error it skips to the next statement so one
// mistake doesn't hide the rest.
final class Parser(tokens: IndexedSeq[Token], reporter: Reporter):
  import Parser.{MaxArguments, ParseError}

  private var current = 0

  // parse/evaluate take a single expression. None after an error.
  def parseExpression(): Option[Expr] =
    try Some(expression())
    catch
      case _: ParseError => None

  def parseProgram(): List[Stmt] =
    val statements = ListBuffer.empty[Stmt]
    while !isAtEnd do
      declaration().foreach(statement => statements += statement)
    statements.toList

  private def declaration(): Option[Stmt] =
    try
      if matchAny(CLASS) then Some(classDeclaration())
      else if matchAny(FUN) then Some(function("function"))
      else if matchAny(VAR) then Some(varDeclaration())
      else Some(statement())
    catch
      case _: ParseError =>
        synchronize()
        None

  private def classDeclaration(): Stmt =
    val name = consume(IDENTIFIER, "Expect class name.")
    val superclass: Option[Expr.Variable] =
      if matchAny(LESS) then
        consume(IDENTIFIER, "Expect superclass name.")
        Some(Expr.Variable(previous))
      else None

    consume(LEFT_BRACE, "Expect '{' before class body.")
    val methods = ListBuffer.empty[Stmt.Function]
    while !check(RIGHT_BRACE) && !isAtEnd do
      methods += function("method")
    consume(RIGHT_BRACE, "Expect '}' after class body.")
    Stmt.Class(name, superclass, methods.toList)

  private def function(kind: String): Stmt.Function =
    val name = consume(IDENTIFIER, s"Expect $kind name.")
    consume(LEFT_PAREN, s"Expect '(' after $kind name.")
    val parameters = ListBuffer.empty[Token]
    if !check(RIGHT_PAREN) then
      // do { ... } while (match(COMMA))
      while
        if parameters.size >= MaxArguments then error(peek, "Can't have more than 255 parameters.")
        parameters += consume(IDENTIFIER, "Expect parameter name.")
        matchAny(COMMA)
      do ()
    consume(RIGHT_PAREN, "Expect ')' after parameters.")
    consume(LEFT_BRACE, s"Expect '{' before $kind body.")
    Stmt.Function(name, parameters.toList, block())

  private def varDeclaration(): Stmt =
    val name = consume(IDENTIFIER, "Expect variable name.")
    val initializer: Option[Expr] = if matchAny(EQUAL) then Some(expression()) else None
    consume(SEMICOLON, "Expect ';' after variable declaration.")
    Stmt.Var(name, initializer)

  private def statement(): Stmt =
    if matchAny(FOR) then forStatement()
    else if matchAny(IF) then ifStatement()
    else if matchAny(PRINT) then
      val value = expression()
      consume(SEMICOLON, "Expect ';' after value.")
      Stmt.Print(value)
    else if matchAny(RETURN) then returnStatement()
    else if matchAny(WHILE) then
      consume(LEFT_PAREN, "Expect '(' after 'while'.")
      val condition = expression()
      consume(RIGHT_PAREN, "Expect ')' after condition.")
      Stmt.While(condition, statement())
    else if matchAny(LEFT_BRACE) then Stmt.Block(block())
    else
      val expr = expression()
      consume(SEMICOLON, "Expect ';' after expression.")
      Stmt.Expression(expr)

  // Desugared into a while loop inside a block.
  private def forStatement(): Stmt =
    consume(LEFT_PAREN, "Expect '(' after 'for'.")
    val initializer: Option[Stmt] =
      if matchAny(SEMICOLON) then None
      else if matchAny(VAR) then Some(varDeclaration())
      else
        val expr = expression()
        consume(SEMICOLON, "Expect ';' after expression.")
        Some(Stmt.Expression(expr))

    val condition: Expr = if check(SEMICOLON) then Expr.Literal(true) else expression()
    consume(SEMICOLON, "Expect ';' after loop condition.")
    val increment: Option[Expr] = if check(RIGHT_PAREN) then None else Some(expression())
    consume(RIGHT_PAREN, "Expect ')' after for clauses.")

    val body: Stmt = increment match
      case Some(inc) => Stmt.Block(List(statement(), Stmt.Expression(inc)))
      case None => statement()
    val loop: Stmt = Stmt.While(condition, body)
    initializer match
      case Some(init) => Stmt.Block(List(init, loop))
      case None => loop

  private def ifStatement(): Stmt =
    consume(LEFT_PAREN, "Expect '(' after 'if'.")
    val condition = expression()
    consume(RIGHT_PAREN, "Expect ')' after if condition.")
    val thenBranch = statement()
    // An else belongs to the nearest if, which is what grabbing it right here does.
    val elseBranch: Option[Stmt] = if matchAny(ELSE) then Some(statement()) else None
    Stmt.If(condition, thenBranch, elseBranch)

  private def returnStatement(): Stmt =
    val keyword = previous
    val value: Option[Expr] = if check(SEMICOLON) then None else Some(expression())
    consume(SEMICOLON, "Expect ';' after return value.")
    Stmt.Return(keyword, value)

  private def block(): List[Stmt] =
    val statements = ListBuffer.empty[Stmt]
    while !check(RIGHT_BRACE) && !isAtEnd do
      declaration().foreach(statement => statements += statement)
    consume(RIGHT_BRACE, "Expect '}' after block.")
    statements.toList

  private def expression(): Expr = assignment()

  private def assignment(): Expr =
    val target = or()
    if matchAny(EQUAL) then
      val equalsToken = previous
      val value = assignment() // right associative: a = b = c
      // We only know it's an assignment after parsing the left side.
      target match
        case Expr.Variable(name) => Expr.Assign(name, value)
        case Expr.Get(obj, name) => Expr.Set(obj, name, value)
        case _ =>
          error(equalsToken, "Invalid assignment target.") // reported, not thrown
          target
    else target

  private def or(): Expr =
    var expr = and()
    while matchAny(OR) do
      val operator = previous
      expr = Expr.Logical(expr, operator, and())
    expr

  private def and(): Expr =
    var expr = equality()
    while matchAny(AND) do
      val operator = previous
      expr = Expr.Logical(expr, operator, equality())
    expr

  private def equality(): Expr =
    var expr = comparison()
    while matchAny(BANG_EQUAL, EQUAL_EQUAL) do
      val operator = previous
      expr = Expr.Binary(expr, operator, comparison())
    expr

  private def comparison(): Expr =
    var expr = term()
    while matchAny(GREATER, GREATER_EQUAL, LESS, LESS_EQUAL) do
      val operator = previous
      expr = Expr.Binary(expr, operator, term())
    expr

  private def term(): Expr =
    var expr = factor()
    while matchAny(MINUS, PLUS) do
      val operator = previous
      expr = Expr.Binary(expr, operator, factor())
    expr

  private def factor(): Expr =
    var expr = unary()
    while matchAny(SLASH, STAR) do
      val operator = previous
      expr = Expr.Binary(expr, operator, unary())
    expr

  private def unary(): Expr =
    if matchAny(BANG, MINUS) then
      val operator = previous
      Expr.Unary(operator, unary())
    else call()

  private def call(): Expr =
    var expr = primary()
    var more = true
    while more do
      if matchAny(LEFT_PAREN) then expr = finishCall(expr)
      else if matchAny(DOT) then expr = Expr.Get(expr, consume(IDENTIFIER, "Expect property name after '.'."))
      else more = false
    expr

  private def finishCall(callee: Expr): Expr =
    val arguments = ListBuffer.empty[Expr]
    if !check(RIGHT_PAREN) then
      // do { ... } while (match(COMMA))
      while
        if arguments.size >= MaxArguments then error(peek, "Can't have more than 255 arguments.")
        arguments += expression()
        matchAny(COMMA)
      do ()
    val paren = consume(RIGHT_PAREN, "Expect ')' after arguments.")
    Expr.Call(callee, paren, arguments.toList)

  private def primary(): Expr =
    if matchAny(FALSE) then Expr.Literal(false)
    else if matchAny(TRUE) then Expr.Literal(true)
    else if matchAny(NIL) then Expr.Literal(null)
    else if matchAny(NUMBER, STRING) then Expr.Literal(previous.literal)
    else if matchAny(SUPER) then
      val keyword = previous
      consume(DOT, "Expect '.' after 'super'.")
      Expr.Super(keyword, consume(IDENTIFIER, "Expect superclass method name."))
    else if matchAny(THIS) then Expr.This(previous)
    else if matchAny(IDENTIFIER) then Expr.Variable(previous)
    else if matchAny(LEFT_PAREN) then
      val expr = expression()
      consume(RIGHT_PAREN, "Expect ')' after expression.")
      Expr.Grouping(expr)
    else throw error(peek, "Expect expression.")

  private def matchAny(types: TokenType*): Boolean =
    if types.exists(check) then
      advance()
      true
    else false

  private def consume(tpe: TokenType, message: String): Token =
    if check(tpe) then advance()
    else throw error(peek, message)

  private def check(tpe: TokenType): Boolean = !isAtEnd && peek.tpe == tpe

  private def advance(): Token =
    if !isAtEnd then current += 1
    previous

  private def isAtEnd: Boolean = peek.tpe == EOF

  private def peek: Token = tokens(current)

  private def previous: Token = tokens(current - 1)

  // Reports immediately; the caller throws the result only if it needs to unwind.
  private def error(token: Token, message: String): ParseError =
    reporter.error(token, message)
    new ParseError

  private def synchronize(): Unit =
    advance()
    while !isAtEnd do
      if previous.tpe == SEMICOLON then return
      peek.tpe match
        case CLASS | FUN | VAR | FOR | IF | WHILE | PRINT | RETURN => return
        case _ => advance()

object Parser:
  private val MaxArguments = 255

  private final class ParseError extends RuntimeException with NoStackTrace
