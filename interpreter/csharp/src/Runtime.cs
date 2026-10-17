namespace Lox;

/// <summary>An error while the program runs. The token gives us the line number for the report.</summary>
sealed class RuntimeError(Token token, string message) : Exception(message)
{
    public Token Token { get; } = token;
}

/// <summary>What a return statement hands back up through the statements it unwinds out of.</summary>
sealed class ReturnValue(object? value)
{
    public object? Value { get; } = value;
}

/// <summary>Anything that can go before (...): functions, classes, and native functions like clock.</summary>
interface ILoxCallable
{
    int Arity { get; }

    object? Call(Interpreter interpreter, List<object?> arguments);
}

sealed class NativeFunction(int arity, Func<List<object?>, object?> body) : ILoxCallable
{
    public int Arity => arity;

    public object? Call(Interpreter interpreter, List<object?> arguments) => body(arguments);

    public override string ToString() => "<native fn>";
}

sealed class LoxFunction(Stmt.Function declaration, LoxEnvironment closure, bool isInitializer) : ILoxCallable
{
    public int Arity => declaration.Params.Count;

    /// <summary>A copy of this method with "this" pointing at the given instance.</summary>
    public LoxFunction Bind(LoxInstance instance)
    {
        var environment = new LoxEnvironment(closure);
        environment.Define("this", instance);
        return new LoxFunction(declaration, environment, isInitializer);
    }

    public object? Call(Interpreter interpreter, List<object?> arguments)
    {
        var environment = new LoxEnvironment(closure);
        for (int i = 0; i < arguments.Count; i++)
        {
            environment.Define(declaration.Params[i].Lexeme, arguments[i]);
        }

        ReturnValue? returned = interpreter.ExecuteBlock(declaration.Body, environment);
        // An initializer always hands back the instance, even after a bare "return;".
        return isInitializer ? closure.GetAt(0, "this") : returned?.Value;
    }

    public override string ToString() => $"<fn {declaration.Name.Lexeme}>";
}

sealed class LoxClass(string name, LoxClass? superclass, Dictionary<string, LoxFunction> methods) : ILoxCallable
{
    public string Name => name;

    /// <summary>Looks in this class first, then up the chain of superclasses.</summary>
    public LoxFunction? FindMethod(string methodName)
    {
        if (methods.TryGetValue(methodName, out LoxFunction? method))
        {
            return method;
        }
        return superclass?.FindMethod(methodName);
    }

    public int Arity => FindMethod("init")?.Arity ?? 0;

    /// <summary>Calling a class makes an instance and runs init, if there is one, with the arguments.</summary>
    public object? Call(Interpreter interpreter, List<object?> arguments)
    {
        var instance = new LoxInstance(this);
        FindMethod("init")?.Bind(instance).Call(interpreter, arguments);
        return instance;
    }

    public override string ToString() => name;
}

sealed class LoxInstance(LoxClass loxClass)
{
    private readonly Dictionary<string, object?> fields = new();

    /// <summary>Fields win over methods, so a field can shadow a method of the same name.</summary>
    public object? Get(Token name)
    {
        if (fields.TryGetValue(name.Lexeme, out object? value))
        {
            return value;
        }
        LoxFunction? method = loxClass.FindMethod(name.Lexeme);
        if (method is not null)
        {
            return method.Bind(this);
        }
        throw new RuntimeError(name, $"Undefined property '{name.Lexeme}'.");
    }

    public void Set(Token name, object? value) => fields[name.Lexeme] = value;

    public override string ToString() => $"{loxClass.Name} instance";
}
