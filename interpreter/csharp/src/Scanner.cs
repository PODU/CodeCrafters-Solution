using System.Globalization;

namespace Lox;

/// <summary>Splits source text into tokens. Bad characters are reported and skipped, so scanning always reaches the end.</summary>
sealed class Scanner(string source, Reporter reporter)
{
    private static readonly Dictionary<string, TokenType> Keywords = new()
    {
        ["and"] = TokenType.AND,
        ["class"] = TokenType.CLASS,
        ["else"] = TokenType.ELSE,
        ["false"] = TokenType.FALSE,
        ["for"] = TokenType.FOR,
        ["fun"] = TokenType.FUN,
        ["if"] = TokenType.IF,
        ["nil"] = TokenType.NIL,
        ["or"] = TokenType.OR,
        ["print"] = TokenType.PRINT,
        ["return"] = TokenType.RETURN,
        ["super"] = TokenType.SUPER,
        ["this"] = TokenType.THIS,
        ["true"] = TokenType.TRUE,
        ["var"] = TokenType.VAR,
        ["while"] = TokenType.WHILE,
    };

    private readonly List<Token> tokens = new();
    private int start;
    private int current;
    private int line = 1;

    public List<Token> ScanTokens()
    {
        while (!IsAtEnd())
        {
            start = current;
            ScanToken();
        }
        tokens.Add(new Token(TokenType.EOF, "", null, line));
        return tokens;
    }

    private void ScanToken()
    {
        char c = Advance();
        switch (c)
        {
            case '(': Add(TokenType.LEFT_PAREN); break;
            case ')': Add(TokenType.RIGHT_PAREN); break;
            case '{': Add(TokenType.LEFT_BRACE); break;
            case '}': Add(TokenType.RIGHT_BRACE); break;
            case ',': Add(TokenType.COMMA); break;
            case '.': Add(TokenType.DOT); break;
            case '-': Add(TokenType.MINUS); break;
            case '+': Add(TokenType.PLUS); break;
            case ';': Add(TokenType.SEMICOLON); break;
            case '*': Add(TokenType.STAR); break;
            case '!': Add(Match('=') ? TokenType.BANG_EQUAL : TokenType.BANG); break;
            case '=': Add(Match('=') ? TokenType.EQUAL_EQUAL : TokenType.EQUAL); break;
            case '<': Add(Match('=') ? TokenType.LESS_EQUAL : TokenType.LESS); break;
            case '>': Add(Match('=') ? TokenType.GREATER_EQUAL : TokenType.GREATER); break;
            case '/':
                if (Match('/'))
                {
                    while (Peek() != '\n' && !IsAtEnd())
                    {
                        Advance(); // a comment runs to the end of the line
                    }
                }
                else
                {
                    Add(TokenType.SLASH);
                }
                break;
            case ' ':
            case '\r':
            case '\t':
                break;
            case '\n':
                line++;
                break;
            case '"':
                ScanString();
                break;
            default:
                if (IsDigit(c))
                {
                    ScanNumber();
                }
                else if (IsAlpha(c))
                {
                    ScanIdentifier();
                }
                else
                {
                    reporter.Error(line, $"Unexpected character: {c}");
                }
                break;
        }
    }

    private void ScanString()
    {
        while (Peek() != '"' && !IsAtEnd())
        {
            if (Peek() == '\n')
            {
                line++; // strings may span lines
            }
            Advance();
        }
        if (IsAtEnd())
        {
            reporter.Error(line, "Unterminated string.");
            return;
        }
        Advance(); // the closing quote
        Add(TokenType.STRING, source[(start + 1)..(current - 1)]);
    }

    private void ScanNumber()
    {
        while (IsDigit(Peek()))
        {
            Advance();
        }
        // A dot only belongs to the number if a digit follows it, so 123. is 123 then a DOT.
        if (Peek() == '.' && IsDigit(PeekNext()))
        {
            Advance();
            while (IsDigit(Peek()))
            {
                Advance();
            }
        }
        Add(TokenType.NUMBER, double.Parse(source[start..current], NumberStyles.AllowDecimalPoint, CultureInfo.InvariantCulture));
    }

    private void ScanIdentifier()
    {
        while (IsAlpha(Peek()) || IsDigit(Peek()))
        {
            Advance();
        }
        Add(Keywords.GetValueOrDefault(source[start..current], TokenType.IDENTIFIER));
    }

    private bool Match(char expected)
    {
        if (IsAtEnd() || source[current] != expected)
        {
            return false;
        }
        current++;
        return true;
    }

    private char Peek() => IsAtEnd() ? '\0' : source[current];

    private char PeekNext() => current + 1 >= source.Length ? '\0' : source[current + 1];

    private char Advance() => source[current++];

    private bool IsAtEnd() => current >= source.Length;

    private void Add(TokenType type, object? literal = null)
    {
        tokens.Add(new Token(type, source[start..current], literal, line));
    }

    private static bool IsDigit(char c) => c is >= '0' and <= '9';

    private static bool IsAlpha(char c) => c is (>= 'a' and <= 'z') or (>= 'A' and <= 'Z') or '_';
}
