/** An error while the program runs. The token gives us the line number for the report. */
final class RuntimeError extends RuntimeException {
    final Token token;

    RuntimeError(Token token, String message) {
        super(message, null, false, false);
        this.token = token;
    }
}
