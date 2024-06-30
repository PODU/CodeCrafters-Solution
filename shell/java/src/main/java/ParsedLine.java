import java.util.List;

/** A whole input line: one command, or several joined by pipes, maybe ending in &. */
record ParsedLine(List<Command> commands, boolean background) {

    record Command(List<String> argv, List<Redirection> redirections) { }

    /** fd is 1 for stdout and 2 for stderr. */
    record Redirection(int fd, String target, boolean append) { }
}
