/** Prints compile and runtime errors in the format the tests expect, and remembers whether there were any. */
class Reporter {
    var hadError = false
        private set

    fun error(line: Int, message: String) = report(line, "", message)

    fun error(token: Token, message: String) {
        if (token.type == TokenType.EOF) {
            report(token.line, " at end", message)
        } else {
            report(token.line, " at '${token.lexeme}'", message)
        }
    }

    fun runtimeError(error: RuntimeError) {
        System.err.print("${error.message}\n[line ${error.token.line}]\n")
        System.err.flush()
    }

    private fun report(line: Int, where: String, message: String) {
        System.err.print("[line $line] Error$where: $message\n")
        System.err.flush()
        hadError = true
    }
}

/** An error while the program runs. The token gives us the line number for the report. */
class RuntimeError(val token: Token, message: String) : RuntimeException(message, null, false, false)
