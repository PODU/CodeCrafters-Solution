namespace Lox;

/// <summary>
/// One scope's variables, plus a link to the scope around it.
/// (Not called Environment, which would clash with System.Environment.)
/// </summary>
sealed class LoxEnvironment(LoxEnvironment? enclosing = null)
{
    private readonly Dictionary<string, object?> values = new();

    public LoxEnvironment? Enclosing { get; } = enclosing;

    /// <summary>Redefining is fine. At the top level, var a = 1; var a = 2; is allowed.</summary>
    public void Define(string name, object? value) => values[name] = value;

    /// <summary>Only used for globals. Locals are found by distance, through GetAt.</summary>
    public object? Get(Token name)
    {
        if (values.TryGetValue(name.Lexeme, out object? value))
        {
            return value;
        }
        if (Enclosing is not null)
        {
            return Enclosing.Get(name);
        }
        throw new RuntimeError(name, $"Undefined variable '{name.Lexeme}'.");
    }

    public void Assign(Token name, object? value)
    {
        if (values.ContainsKey(name.Lexeme))
        {
            values[name.Lexeme] = value;
        }
        else if (Enclosing is not null)
        {
            Enclosing.Assign(name, value);
        }
        else
        {
            throw new RuntimeError(name, $"Undefined variable '{name.Lexeme}'.");
        }
    }

    public object? GetAt(int distance, string name)
    {
        return Ancestor(distance).values.TryGetValue(name, out object? value) ? value : null;
    }

    public void AssignAt(int distance, Token name, object? value)
    {
        Ancestor(distance).values[name.Lexeme] = value;
    }

    private LoxEnvironment Ancestor(int distance)
    {
        LoxEnvironment environment = this;
        for (int i = 0; i < distance; i++)
        {
            environment = environment.Enclosing!;
        }
        return environment;
    }
}
