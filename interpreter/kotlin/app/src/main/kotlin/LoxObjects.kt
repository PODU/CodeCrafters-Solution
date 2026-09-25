/** Anything that can go before (...): functions, classes, and native functions like clock. */
interface LoxCallable {
    fun arity(): Int

    fun call(interpreter: Interpreter, arguments: List<Any?>): Any?
}

/** A function implemented in Kotlin, like clock(). */
class NativeFunction(private val arity: Int, private val body: (List<Any?>) -> Any?) : LoxCallable {
    override fun arity(): Int = arity

    override fun call(interpreter: Interpreter, arguments: List<Any?>): Any? = body(arguments)

    override fun toString(): String = "<native fn>"
}

/** Unwinds out of a function body when a return statement runs. */
class ReturnSignal(val value: Any?) : RuntimeException(null, null, false, false)

class LoxFunction(
    private val declaration: Stmt.Function,
    private val closure: Environment,
    private val isInitializer: Boolean,
) : LoxCallable {
    /** A copy of this method with "this" pointing at the given instance. */
    fun bind(instance: LoxInstance): LoxFunction {
        return LoxFunction(declaration, Environment(closure).apply { define("this", instance) }, isInitializer)
    }

    override fun arity(): Int = declaration.params.size

    override fun call(interpreter: Interpreter, arguments: List<Any?>): Any? {
        val environment = Environment(closure)
        for (i in arguments.indices) {
            environment.define(declaration.params[i].lexeme, arguments[i])
        }
        try {
            interpreter.executeBlock(declaration.body, environment)
        } catch (returned: ReturnSignal) {
            // A bare "return;" inside init still hands back the instance.
            return if (isInitializer) closure.getAt(0, "this") else returned.value
        }
        return if (isInitializer) closure.getAt(0, "this") else null
    }

    override fun toString(): String = "<fn ${declaration.name.lexeme}>"
}

class LoxClass(
    val name: String,
    private val superclass: LoxClass?,
    private val methods: Map<String, LoxFunction>,
) : LoxCallable {
    /** Looks in this class first, then up the chain of superclasses. */
    fun findMethod(name: String): LoxFunction? = methods[name] ?: superclass?.findMethod(name)

    /** Calling a class makes an instance and runs init, if there is one, with the arguments. */
    override fun call(interpreter: Interpreter, arguments: List<Any?>): Any? {
        val instance = LoxInstance(this)
        findMethod("init")?.bind(instance)?.call(interpreter, arguments)
        return instance
    }

    override fun arity(): Int = findMethod("init")?.arity() ?: 0

    override fun toString(): String = name
}

class LoxInstance(private val loxClass: LoxClass) {
    private val fields = HashMap<String, Any?>()

    /** Fields win over methods, so a field can shadow a method of the same name. */
    fun get(name: Token): Any? {
        if (fields.containsKey(name.lexeme)) return fields[name.lexeme]
        loxClass.findMethod(name.lexeme)?.let { return it.bind(this) }
        throw RuntimeError(name, "Undefined property '${name.lexeme}'.")
    }

    fun set(name: Token, value: Any?) {
        fields[name.lexeme] = value
    }

    override fun toString(): String = "${loxClass.name} instance"
}
