import java.io.File;
import java.io.IOException;
import java.lang.ProcessBuilder.Redirect;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.List;

/**
 * Java has no API for raw terminal input, so we ask stty. The usual settings go
 * back on while a command runs, otherwise it would get our raw terminal too.
 */
final class Terminal {
    private final String stty = findStty();
    private final String originalSettings = runStty("-g");
    private volatile boolean raw;

    Terminal() {
        if (isInteractive()) {
            Runtime.getRuntime().addShutdownHook(new Thread(this::leaveRawMode));
        }
    }

    /** False when stdin is a pipe or a file, since stty refuses to read those settings. */
    boolean isInteractive() {
        return originalSettings != null;
    }

    void enterRawMode() {
        // -isig hands us Ctrl-C as a plain byte, so it can clear the line while editing.
        runStty("-icanon", "-echo", "-isig", "min", "1", "time", "0");
        raw = true;
    }

    void leaveRawMode() {
        if (raw) {
            runStty(originalSettings);
            raw = false;
        }
    }

    /** Output on success, null on failure. stty works on whatever its stdin is, so it inherits ours. */
    private String runStty(String... args) {
        List<String> command = new ArrayList<>(List.of(stty));
        command.addAll(List.of(args));
        try {
            Process process = new ProcessBuilder(command)
                    .redirectInput(Redirect.INHERIT)
                    .redirectError(Redirect.DISCARD)
                    .start();
            String output = new String(process.getInputStream().readAllBytes(), StandardCharsets.UTF_8).strip();
            return process.waitFor() == 0 ? output : null;
        } catch (IOException e) {
            return null;
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
            return null;
        }
    }

    // The user is free to set PATH to anything, and that shouldn't break line editing.
    private static String findStty() {
        for (String candidate : List.of("/bin/stty", "/usr/bin/stty")) {
            if (new File(candidate).canExecute()) {
                return candidate;
            }
        }
        return "stty";
    }
}
