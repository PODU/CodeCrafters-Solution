/** Thrown by the exit builtin and caught by the main loop, which does the cleanup. */
final class ExitRequest extends RuntimeException {
    final int status;

    ExitRequest(int status) {
        super(null, null, false, false);
        this.status = status;
    }
}
