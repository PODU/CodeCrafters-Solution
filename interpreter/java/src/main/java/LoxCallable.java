import java.util.List;

/** Anything that can go before (...): functions, classes, and native functions like clock. */
interface LoxCallable {
    int arity();

    Object call(Interpreter interpreter, List<Object> arguments);
}
