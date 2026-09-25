/** One scope's variables, plus a link to the scope around it. */
class Environment(val enclosing: Environment? = null) {
    private val values = HashMap<String, Any?>()

    /** Redefining is fine. At the top level, var a = 1; var a = 2; is allowed. */
    fun define(name: String, value: Any?) {
        values[name] = value
    }

    /** Only used for globals. Locals are found by distance, through getAt. */
    fun get(name: Token): Any? {
        if (values.containsKey(name.lexeme)) return values[name.lexeme]
        if (enclosing != null) return enclosing.get(name)
        throw RuntimeError(name, "Undefined variable '${name.lexeme}'.")
    }

    fun assign(name: Token, value: Any?) {
        when {
            values.containsKey(name.lexeme) -> values[name.lexeme] = value
            enclosing != null -> enclosing.assign(name, value)
            else -> throw RuntimeError(name, "Undefined variable '${name.lexeme}'.")
        }
    }

    fun getAt(distance: Int, name: String): Any? = ancestor(distance).values[name]

    fun assignAt(distance: Int, name: Token, value: Any?) {
        ancestor(distance).values[name.lexeme] = value
    }

    private fun ancestor(distance: Int): Environment {
        var environment = this
        repeat(distance) { environment = environment.enclosing!! }
        return environment
    }
}
