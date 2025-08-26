package codecrafters_interpreter

import java.io.{BufferedOutputStream, FileDescriptor, FileOutputStream, IOException, PrintStream}
import java.nio.charset.StandardCharsets
import java.nio.file.{Files, Path}

object Main:
  // Same exit codes as the book's jlox, which got them from sysexits.h.
  private val SyntaxErrorCode = 65
  private val RuntimeErrorCode = 70

  def main(args: Array[String]): Unit =
    val exitCode =
      if args.length < 2 then
        System.err.print("Usage: ./your_program.sh tokenize|parse|evaluate|run <filename>\n")
        1
      else
        readSource(args(1)) match
          case Some(source) => dispatch(args(0), source)
          case None => 1
    System.exit(exitCode)

  private def readSource(path: String): Option[String] =
    try Some(Files.readString(Path.of(path), StandardCharsets.UTF_8))
    catch
      case e: IOException =>
        System.err.print(s"Error reading file: ${e.getMessage}\n")
        None

  private def dispatch(command: String, source: String): Int =
    // Buffered; flushed once at the end, after any error has been printed.
    val out = new PrintStream(
      new BufferedOutputStream(new FileOutputStream(FileDescriptor.out)), false, StandardCharsets.UTF_8)
    try
      command match
        case "tokenize" => tokenize(source, out)
        case "parse" => parse(source, out)
        case "evaluate" => evaluate(source, out)
        case "run" => run(source, out)
        case _ =>
          System.err.print(s"Unknown command: $command\n")
          1
    finally out.flush()

  private def writeLine(out: PrintStream, text: String): Unit = out.print(text + "\n")

  private def tokenize(source: String, out: PrintStream): Int =
    val reporter = new Reporter
    for token <- new Scanner(source, reporter).scanTokens() do
      writeLine(out, s"${token.tpe} ${token.lexeme} ${Numbers.describeLiteral(token.literal)}")
    if reporter.hadError then SyntaxErrorCode else 0

  private def parse(source: String, out: PrintStream): Int =
    val reporter = new Reporter
    val parser = new Parser(new Scanner(source, reporter).scanTokens(), reporter)
    parser.parseExpression() match
      case Some(expression) if !reporter.hadError =>
        writeLine(out, AstPrinter.print(expression))
        0
      case _ => SyntaxErrorCode

  private def evaluate(source: String, out: PrintStream): Int =
    val reporter = new Reporter
    val parser = new Parser(new Scanner(source, reporter).scanTokens(), reporter)
    parser.parseExpression() match
      case Some(expression) if !reporter.hadError =>
        try
          val text = new Interpreter(out).evaluate(expression) match
            case number: Double => Numbers.compact(number)
            case other => Interpreter.stringify(other)
          writeLine(out, text)
          0
        catch
          case error: RuntimeError =>
            reporter.runtimeError(error)
            RuntimeErrorCode
      case _ => SyntaxErrorCode

  private def run(source: String, out: PrintStream): Int =
    val reporter = new Reporter
    val program = new Parser(new Scanner(source, reporter).scanTokens(), reporter).parseProgram()
    if reporter.hadError then SyntaxErrorCode
    else
      val interpreter = new Interpreter(out)
      new Resolver(interpreter, reporter).resolve(program)
      if reporter.hadError then SyntaxErrorCode
      else
        try
          interpreter.execute(program)
          0
        catch
          case error: RuntimeError =>
            out.flush() // whatever the program printed before failing still belongs on screen first
            reporter.runtimeError(error)
            RuntimeErrorCode

final class Reporter:
  private var errorSeen = false

  def hadError: Boolean = errorSeen

  def error(line: Int, message: String): Unit = report(line, "", message)

  def error(token: Token, message: String): Unit =
    if token.tpe == TokenType.EOF then report(token.line, " at end", message)
    else report(token.line, s" at '${token.lexeme}'", message)

  def runtimeError(failure: RuntimeError): Unit =
    System.err.print(s"${failure.getMessage}\n[line ${failure.token.line}]\n")

  private def report(line: Int, where: String, message: String): Unit =
    System.err.print(s"[line $line] Error$where: $message\n")
    errorSeen = true
