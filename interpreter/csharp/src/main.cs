using System.Text;
using Lox;

// UTF-8 without a BOM and "\n" line endings on every platform. Stdout is buffered and flushed once at the end;
// stderr is flushed as it's written.
var stdout = new StreamWriter(Console.OpenStandardOutput(), new UTF8Encoding(false)) { NewLine = "\n" };
var stderr = new StreamWriter(Console.OpenStandardError(), new UTF8Encoding(false)) { NewLine = "\n", AutoFlush = true };

if (args.Length < 2)
{
    stderr.WriteLine("Usage: ./your_program.sh tokenize|parse|evaluate|run <filename>");
    return ExitCodes.Usage;
}

string command = args[0];
string source;
try
{
    source = File.ReadAllText(args[1], new UTF8Encoding(false));
}
catch (Exception e) when (e is IOException or UnauthorizedAccessException)
{
    stderr.WriteLine($"Error reading file: {e.Message}");
    return ExitCodes.Usage;
}

// Tree-walking is deeply recursive, so run on a thread with a roomy stack.
int exitCode = ExitCodes.Usage;
var worker = new Thread(() => exitCode = RunCommand(command, source, stdout, stderr), 256 * 1024 * 1024);
worker.Start();
worker.Join();

stdout.Flush();
return exitCode;

static int RunCommand(string command, string source, TextWriter stdout, TextWriter stderr)
{
    var reporter = new Reporter(stderr);
    switch (command)
    {
        case "tokenize":
            return Tokenize(source, stdout, reporter);
        case "parse":
            return Parse(source, stdout, reporter);
        case "evaluate":
            return Evaluate(source, stdout, reporter);
        case "run":
            return Run(source, stdout, reporter);
        default:
            stderr.WriteLine($"Unknown command: {command}");
            return ExitCodes.Usage;
    }
}

static int Tokenize(string source, TextWriter stdout, Reporter reporter)
{
    foreach (Token token in new Scanner(source, reporter).ScanTokens())
    {
        stdout.WriteLine($"{token.Type} {token.Lexeme} {Numbers.DescribeLiteral(token.Literal)}");
    }
    return reporter.HadError ? ExitCodes.SyntaxError : ExitCodes.Ok;
}

static int Parse(string source, TextWriter stdout, Reporter reporter)
{
    Expr? expression = new Parser(new Scanner(source, reporter).ScanTokens(), reporter).ParseExpression();
    if (reporter.HadError || expression is null)
    {
        return ExitCodes.SyntaxError;
    }
    stdout.WriteLine(AstPrinter.Print(expression));
    return ExitCodes.Ok;
}

static int Evaluate(string source, TextWriter stdout, Reporter reporter)
{
    Expr? expression = new Parser(new Scanner(source, reporter).ScanTokens(), reporter).ParseExpression();
    if (reporter.HadError || expression is null)
    {
        return ExitCodes.SyntaxError;
    }
    try
    {
        object? value = new Interpreter(stdout).Evaluate(expression);
        stdout.WriteLine(value is double number ? Numbers.Compact(number) : Interpreter.Stringify(value));
        return ExitCodes.Ok;
    }
    catch (RuntimeError error)
    {
        reporter.ReportRuntimeError(error);
        return ExitCodes.RuntimeError;
    }
}

static int Run(string source, TextWriter stdout, Reporter reporter)
{
    List<Stmt> program = new Parser(new Scanner(source, reporter).ScanTokens(), reporter).ParseProgram();
    if (reporter.HadError)
    {
        return ExitCodes.SyntaxError;
    }

    var interpreter = new Interpreter(stdout);
    new Resolver(interpreter, reporter).Resolve(program);
    if (reporter.HadError)
    {
        return ExitCodes.SyntaxError;
    }

    try
    {
        interpreter.Execute(program);
        return ExitCodes.Ok;
    }
    catch (RuntimeError error)
    {
        stdout.Flush(); // whatever the program printed before failing still belongs on screen first
        reporter.ReportRuntimeError(error);
        return ExitCodes.RuntimeError;
    }
}
