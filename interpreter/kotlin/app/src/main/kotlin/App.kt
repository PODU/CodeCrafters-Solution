import java.io.BufferedOutputStream
import java.io.File
import java.io.FileDescriptor
import java.io.FileOutputStream
import java.io.IOException
import java.io.PrintStream
import kotlin.system.exitProcess

// Same exit codes as the book's jlox, which got them from sysexits.h.
private const val SYNTAX_ERROR = 65
private const val RUNTIME_ERROR = 70

fun main(args: Array<String>) {
    if (args.size < 2) {
        System.err.print("Usage: ./your_program.sh tokenize|parse|evaluate|run <filename>\n")
        exitProcess(1)
    }

    val source = try {
        File(args[1]).readText(Charsets.UTF_8)
    } catch (e: IOException) {
        System.err.print("Error reading file: ${e.message}\n")
        exitProcess(1)
    }

    // Output is buffered, so it's flushed once at the end, after any error has been printed.
    val out = PrintStream(BufferedOutputStream(FileOutputStream(FileDescriptor.out), 1 shl 16), false, Charsets.UTF_8)
    val exitCode = try {
        when (args[0]) {
            "tokenize" -> tokenize(source, out)
            "parse" -> parse(source, out)
            "evaluate" -> evaluate(source, out)
            "run" -> run(source, out)
            else -> {
                System.err.print("Unknown command: ${args[0]}\n")
                1
            }
        }
    } finally {
        out.flush()
    }
    exitProcess(exitCode)
}

private fun tokenize(source: String, out: PrintStream): Int {
    val reporter = Reporter()
    for (token in Scanner(source, reporter).scanTokens()) {
        out.print("${token.type} ${token.lexeme} ${Numbers.describeLiteral(token.literal)}\n")
    }
    return if (reporter.hadError) SYNTAX_ERROR else 0
}

private fun parse(source: String, out: PrintStream): Int {
    val reporter = Reporter()
    val expression = Parser(Scanner(source, reporter).scanTokens(), reporter).parseExpression()
    if (reporter.hadError || expression == null) return SYNTAX_ERROR
    out.print(AstPrinter.print(expression) + "\n")
    return 0
}

private fun evaluate(source: String, out: PrintStream): Int {
    val reporter = Reporter()
    val expression = Parser(Scanner(source, reporter).scanTokens(), reporter).parseExpression()
    if (reporter.hadError || expression == null) return SYNTAX_ERROR
    return try {
        val value = Interpreter(out).evaluate(expression)
        out.print((if (value is Double) Numbers.compact(value) else Interpreter.stringify(value)) + "\n")
        0
    } catch (error: RuntimeError) {
        reporter.runtimeError(error)
        RUNTIME_ERROR
    }
}

private fun run(source: String, out: PrintStream): Int {
    val reporter = Reporter()
    val program = Parser(Scanner(source, reporter).scanTokens(), reporter).parseProgram()
    if (reporter.hadError) return SYNTAX_ERROR

    val interpreter = Interpreter(out)
    Resolver(interpreter, reporter).resolve(program)
    if (reporter.hadError) return SYNTAX_ERROR

    return try {
        interpreter.execute(program)
        0
    } catch (error: RuntimeError) {
        out.flush() // whatever the program printed before failing still belongs on screen first
        reporter.runtimeError(error)
        RUNTIME_ERROR
    }
}
