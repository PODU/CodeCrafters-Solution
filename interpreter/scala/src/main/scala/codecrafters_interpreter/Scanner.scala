package codecrafters_interpreter

import scala.collection.mutable.ArrayBuffer

import TokenType.*

// Bad characters are reported and skipped, so scanning always reaches the end.
final class Scanner(source: String, reporter: Reporter):
  private val tokens = ArrayBuffer.empty[Token]
  private var start = 0
  private var current = 0
  private var line = 1

  def scanTokens(): Vector[Token] =
    while !isAtEnd do
      start = current
      scanToken()
    tokens += Token(EOF, "", null, line)
    tokens.toVector

  private def scanToken(): Unit =
    val c = advance()
    c match
      case '(' => add(LEFT_PAREN)
      case ')' => add(RIGHT_PAREN)
      case '{' => add(LEFT_BRACE)
      case '}' => add(RIGHT_BRACE)
      case ',' => add(COMMA)
      case '.' => add(DOT)
      case '-' => add(MINUS)
      case '+' => add(PLUS)
      case ';' => add(SEMICOLON)
      case '*' => add(STAR)
      case '!' => add(if matchChar('=') then BANG_EQUAL else BANG)
      case '=' => add(if matchChar('=') then EQUAL_EQUAL else EQUAL)
      case '<' => add(if matchChar('=') then LESS_EQUAL else LESS)
      case '>' => add(if matchChar('=') then GREATER_EQUAL else GREATER)
      case '/' =>
        if matchChar('/') then
          while peek != '\n' && !isAtEnd do current += 1
        else add(SLASH)
      case ' ' | '\r' | '\t' => ()
      case '\n' => line += 1
      case '"' => string()
      case _ =>
        if isDigit(c) then number()
        else if isAlpha(c) then identifier()
        else reporter.error(line, s"Unexpected character: $c")

  private def string(): Unit =
    while peek != '"' && !isAtEnd do
      if peek == '\n' then line += 1 // strings may span lines
      current += 1
    if isAtEnd then reporter.error(line, "Unterminated string.")
    else
      current += 1 // the closing quote
      add(STRING, source.substring(start + 1, current - 1))

  private def number(): Unit =
    while isDigit(peek) do current += 1
    // A dot only belongs to the number if a digit follows it, so 123. is 123 then a DOT.
    if peek == '.' && isDigit(peekNext) then
      current += 1
      while isDigit(peek) do current += 1
    add(NUMBER, java.lang.Double.parseDouble(source.substring(start, current)))

  private def identifier(): Unit =
    while isAlpha(peek) || isDigit(peek) do current += 1
    add(Scanner.Keywords.getOrElse(source.substring(start, current), IDENTIFIER))

  private def matchChar(expected: Char): Boolean =
    if isAtEnd || source.charAt(current) != expected then false
    else
      current += 1
      true

  private def peek: Char = if isAtEnd then '\u0000' else source.charAt(current)

  private def peekNext: Char = if current + 1 >= source.length then '\u0000' else source.charAt(current + 1)

  private def advance(): Char =
    val c = source.charAt(current)
    current += 1
    c

  private def isAtEnd: Boolean = current >= source.length

  private def add(tpe: TokenType, literal: Any = null): Unit =
    tokens += Token(tpe, source.substring(start, current), literal, line)

  private def isDigit(c: Char): Boolean = c >= '0' && c <= '9'

  private def isAlpha(c: Char): Boolean = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_'

object Scanner:
  private val Keywords: Map[String, TokenType] = Map(
    "and" -> AND, "class" -> CLASS, "else" -> ELSE, "false" -> FALSE,
    "for" -> FOR, "fun" -> FUN, "if" -> IF, "nil" -> NIL,
    "or" -> OR, "print" -> PRINT, "return" -> RETURN, "super" -> SUPER,
    "this" -> THIS, "true" -> TRUE, "var" -> VAR, "while" -> WHILE
  )
