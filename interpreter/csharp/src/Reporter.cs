namespace Lox;

/// <summary>Same exit codes as the book's jlox, which got them from sysexits.h.</summary>
static class ExitCodes
{
    public const int Ok = 0;
    public const int Usage = 1;
    public const int SyntaxError = 65;
    public const int RuntimeError = 70;
}

/// <summary>Prints compile and runtime errors in the format the tests expect, and remembers whether there were any.</summary>
sealed class Reporter(TextWriter errors)
{
    public bool HadError { get; private set; }

    public void Error(int line, string message) => Report(line, "", message);

    public void Error(Token token, string message)
    {
        string where = token.Type == TokenType.EOF ? " at end" : $" at '{token.Lexeme}'";
        Report(token.Line, where, message);
    }

    public void ReportRuntimeError(RuntimeError error)
    {
        errors.WriteLine($"{error.Message}\n[line {error.Token.Line}]");
    }

    private void Report(int line, string where, string message)
    {
        errors.WriteLine($"[line {line}] Error{where}: {message}");
        HadError = true;
    }
}
