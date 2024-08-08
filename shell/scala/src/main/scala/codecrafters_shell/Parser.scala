package codecrafters_shell

import scala.collection.mutable.ArrayBuffer

// fd: 1 = stdout, 2 = stderr
final case class Redirection(fd: Int, target: String, append: Boolean)

final case class Command(argv: List[String], redirections: List[Redirection])

final case class ParsedLine(commands: List[Command], background: Boolean)

final class ShellSyntaxError(val token: String) extends Exception(s"syntax error near unexpected token `$token'")

object Parser:
  private def isNameChar(c: Char): Boolean =
    c == '_' || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')

  def isValidName(name: String): Boolean =
    name.nonEmpty && !name.head.isDigit && name.forall(isNameChar)

  def parse(line: String, lookup: String => Option[String]): ParsedLine = new Parser(line, lookup).run()

// Quotes, escapes, $VAR and the |, &, > operators in one pass. Expansion lives
// here because word splitting depends on the surrounding quotes.
private final class Parser(input: String, lookup: String => Option[String]):
  import Parser.*

  private var pos = 0
  private val word = new StringBuilder
  private var inWord = false
  private var plain = true // the current word has no quotes, escapes or expansions

  private val commands = ArrayBuffer.empty[Command]
  private val argv = ArrayBuffer.empty[String]
  private val redirections = ArrayBuffer.empty[Redirection]
  private var hasContent = false

  // Set after something like 2>> while we wait for the file name.
  private var expectingTarget = false
  private var targetFd = 1
  private var targetAppend = false
  private var background = false

  def run(): ParsedLine =
    while pos < input.length do
      input(pos) match
        case '\'' => singleQuoted()
        case '"'  => doubleQuoted()
        case '\\' => escape()
        case '$'  => expansion(quoted = false)
        case '|'  => pipe()
        case '&'  => ampersand()
        case '>'  => redirection()
        case '~'  => tilde()
        case c =>
          if c.isWhitespace then endWord()
          else
            startWord()
            word += c
          pos += 1

    endWord()
    if expectingTarget then throw ShellSyntaxError("newline")
    if hasContent then endCommand()
    else if commands.nonEmpty then throw ShellSyntaxError("newline") // the line ended right after a |
    ParsedLine(commands.toList, background)

  private def singleQuoted(): Unit =
    startQuotedWord()
    val close = input.indexOf('\'', pos + 1)
    val end = if close < 0 then input.length else close
    word ++= input.substring(pos + 1, end)
    pos = end + 1

  private def doubleQuoted(): Unit =
    startQuotedWord()
    pos += 1
    while pos < input.length && input(pos) != '"' do
      val c = input(pos)
      if c == '\\' && pos + 1 < input.length && "\"\\$`\n".contains(input(pos + 1)) then
        word += input(pos + 1)
        pos += 2
      else if c == '$' then expansion(quoted = true)
      else
        word += c
        pos += 1
    pos += 1

  private def escape(): Unit =
    startQuotedWord()
    if pos + 1 < input.length then word += input(pos + 1)
    pos += 2

  // $NAME and ${NAME}; anything else is a literal $.
  private def expansion(quoted: Boolean): Unit =
    val (nameStart, nameEnd, next) =
      if pos + 1 < input.length && input(pos + 1) == '{' then
        val close = input.indexOf('}', pos + 2)
        (pos + 2, close, close + 1)
      else
        var end = pos + 1
        while end < input.length && isNameChar(input(end)) do end += 1
        (pos + 1, end, end)

    if nameEnd < 0 || !isValidName(input.substring(nameStart, nameEnd)) then
      if !quoted then startWord()
      word += '$'
      pos += 1
    else
      val value = lookup(input.substring(nameStart, nameEnd))
      pos = next
      plain = false
      hasContent = true
      value match
        case None => // an unset name adds nothing, not even an empty word
        case Some(text) if quoted => word ++= text
        case Some(text) =>
          // Unquoted values get split on whitespace, so `$a` with a="x y" passes two args.
          for c <- text do
            if c.isWhitespace then endWord()
            else
              startWord()
              word += c
          plain = false

  private def pipe(): Unit =
    endWord()
    if expectingTarget || !hasContent then throw ShellSyntaxError("|")
    endCommand()
    pos += 1

  private def ampersand(): Unit =
    endWord()
    // There's no && or mid-line &, so the only legal place is the very end.
    if expectingTarget || !hasContent || input.substring(pos + 1).trim.nonEmpty then throw ShellSyntaxError("&")
    background = true
    pos = input.length

  private def redirection(): Unit =
    var fd = 1
    // The 2 in `cmd 2> file` arrives as an ordinary word, so claim it here.
    // `cmd "2"> file` and `cmd a2> file` stay as normal arguments.
    if inWord && plain && (word.toString == "1" || word.toString == "2") then
      fd = word.charAt(0) - '0'
      word.clear()
      inWord = false
    endWord()
    if expectingTarget then throw ShellSyntaxError(">")
    val append = pos + 1 < input.length && input(pos + 1) == '>'
    pos += (if append then 2 else 1)
    expectingTarget = true
    targetFd = fd
    targetAppend = append
    hasContent = true

  private def tilde(): Unit =
    val standsAlone = pos + 1 == input.length || input(pos + 1) == '/' || input(pos + 1).isWhitespace
    lookup("HOME") match
      case Some(home) if !inWord && standsAlone =>
        startQuotedWord()
        word ++= home
      case _ =>
        startWord()
        word += '~'
    pos += 1

  private def startWord(): Unit =
    if !inWord then
      inWord = true
      plain = true
    hasContent = true

  private def startQuotedWord(): Unit =
    startWord()
    plain = false

  private def endWord(): Unit =
    if inWord then
      if expectingTarget then
        redirections += Redirection(targetFd, word.toString, targetAppend)
        expectingTarget = false
      else argv += word.toString
      word.clear()
      inWord = false

  private def endCommand(): Unit =
    commands += Command(argv.toList, redirections.toList)
    argv.clear()
    redirections.clear()
    hasContent = false
