import java.io.BufferedOutputStream;
import java.io.FileDescriptor;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.PrintStream;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.List;

public class Main {
    // Same exit codes as the book's jlox, which got them from sysexits.h.
    private static final int SYNTAX_ERROR = 65;
    private static final int RUNTIME_ERROR = 70;

    public static void main(String[] args) {
        if (args.length < 2) {
            System.err.println("Usage: ./your_program.sh tokenize|parse|evaluate|run <filename>");
            System.exit(1);
        }

        String source;
        try {
            source = Files.readString(Path.of(args[1]));
        } catch (IOException e) {
            System.err.println("Error reading file: " + e.getMessage());
            System.exit(1);
            return;
        }

        // Output is buffered, so it's flushed once at the end, after any error has been printed.
        PrintStream out = new PrintStream(
                new BufferedOutputStream(new FileOutputStream(FileDescriptor.out)), false, StandardCharsets.UTF_8);
        int exitCode;
        try {
            exitCode = switch (args[0]) {
                case "tokenize" -> tokenize(source, out);
                case "parse" -> parse(source, out);
                case "evaluate" -> evaluate(source, out);
                case "run" -> run(source, out);
                default -> {
                    System.err.println("Unknown command: " + args[0]);
                    yield 1;
                }
            };
        } finally {
            out.flush();
        }
        System.exit(exitCode);
    }

    private static int tokenize(String source, PrintStream out) {
        Reporter reporter = new Reporter();
        for (Token token : new Scanner(source, reporter).scanTokens()) {
            out.println(token.type() + " " + token.lexeme() + " " + Numbers.describeLiteral(token.literal()));
        }
        return reporter.hadError ? SYNTAX_ERROR : 0;
    }

    private static int parse(String source, PrintStream out) {
        Reporter reporter = new Reporter();
        Expr expression = new Parser(new Scanner(source, reporter).scanTokens(), reporter).parseExpression();
        if (reporter.hadError) {
            return SYNTAX_ERROR;
        }
        out.println(AstPrinter.print(expression));
        return 0;
    }

    private static int evaluate(String source, PrintStream out) {
        Reporter reporter = new Reporter();
        Expr expression = new Parser(new Scanner(source, reporter).scanTokens(), reporter).parseExpression();
        if (reporter.hadError) {
            return SYNTAX_ERROR;
        }
        try {
            Object value = new Interpreter(out).evaluate(expression);
            out.println(value instanceof Double number ? Numbers.compact(number) : Interpreter.stringify(value));
            return 0;
        } catch (RuntimeError error) {
            reporter.runtimeError(error);
            return RUNTIME_ERROR;
        }
    }

    private static int run(String source, PrintStream out) {
        Reporter reporter = new Reporter();
        List<Stmt> program = new Parser(new Scanner(source, reporter).scanTokens(), reporter).parseProgram();
        if (reporter.hadError) {
            return SYNTAX_ERROR;
        }

        Interpreter interpreter = new Interpreter(out);
        new Resolver(interpreter, reporter).resolve(program);
        if (reporter.hadError) {
            return SYNTAX_ERROR;
        }

        try {
            interpreter.execute(program);
            return 0;
        } catch (RuntimeError error) {
            out.flush(); // whatever the program printed before failing still belongs on screen first
            reporter.runtimeError(error);
            return RUNTIME_ERROR;
        }
    }
}
