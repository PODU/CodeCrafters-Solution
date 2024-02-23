/** Thrown from inside a command. The message goes back to the client as an error reply. */
final class CommandError extends RuntimeException {
    CommandError(String message) {
        super(message, null, false, false);
    }

    static CommandError wrongType() {
        return new CommandError("WRONGTYPE Operation against a key holding the wrong kind of value");
    }
}
