import java.io.IOException;
import java.nio.file.Path;
import java.util.HashMap;
import java.util.Map;
import java.util.TreeMap;

/** The read-eval-print loop, plus the state that builtins are allowed to change. */
final class Shell {
    private static final String PROMPT = "$ ";

    final History history = new History();
    final JobTable jobs = new JobTable();
    final Map<String, String> variables = new TreeMap<>();
    final Map<String, String> completionScripts = new HashMap<>();

    // A JVM can't chdir, so the working directory is just a value we keep and
    // hand to every child process and every relative path we open.
    private Path workingDirectory = Path.of("").toAbsolutePath();

    private final CommandRunner runner = new CommandRunner(this);
    private final LineEditor editor = new LineEditor(new Terminal(), history, new Completer(this));

    int run() {
        String historyFile = System.getenv("HISTFILE");
        if (historyFile != null) {
            history.loadAtStartup(resolvePath(historyFile));
        }

        int exitStatus = 0;
        try {
            while (true) {
                jobs.reportFinishedJobs(System.out);

                String line = editor.readLine(PROMPT);
                if (line == null) {
                    break;
                }
                if (line.isBlank()) {
                    continue;
                }
                history.add(line);
                execute(line);
            }
        } catch (ExitRequest exit) {
            exitStatus = exit.status;
        } catch (IOException e) {
            System.err.println("shell: lost the terminal: " + e.getMessage());
            exitStatus = 1;
        }

        if (historyFile != null) {
            history.appendUnsavedQuietly(resolvePath(historyFile));
        }
        return exitStatus;
    }

    private void execute(String line) {
        ParsedLine parsed;
        try {
            parsed = CommandParser.parse(line, this::variable);
        } catch (CommandParser.SyntaxError e) {
            System.err.println("syntax error near unexpected token `" + e.token + "'");
            return;
        }
        if (parsed.commands().isEmpty()) {
            return;
        }

        RunningPipeline pipeline = runner.start(parsed.commands(), parsed.background());
        if (parsed.background()) {
            System.out.println("[" + jobs.add(pipeline, withoutTrailingAmpersand(line)) + "] " + pipeline.pid());
        } else {
            pipeline.waitUntilFinished();
        }
    }

    private static String withoutTrailingAmpersand(String line) {
        String trimmed = line.strip();
        return trimmed.substring(0, trimmed.length() - 1).strip();
    }

    /** Shell variables win, then the environment. Null if it's set in neither. */
    String variable(String name) {
        String value = variables.get(name);
        return value != null ? value : System.getenv(name);
    }

    Path workingDirectory() {
        return workingDirectory;
    }

    void changeDirectory(Path directory) {
        workingDirectory = directory;
    }

    Path resolvePath(String path) {
        return workingDirectory.resolve(path);
    }
}
