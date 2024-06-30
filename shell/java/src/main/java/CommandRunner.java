import java.io.Closeable;
import java.io.File;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.io.PrintStream;
import java.lang.ProcessBuilder.Redirect;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.util.ArrayList;
import java.util.List;
import java.util.Set;

/** Starts commands and wires them together. Handles both programs and builtins. */
final class CommandRunner {
    static final File NO_INPUT = new File(File.separatorChar == '\\' ? "NUL" : "/dev/null");

    // In a pipeline each part is really a subshell, so these can't affect us.
    private static final Set<String> SHELL_ONLY = Set.of("cd", "exit");

    private final Shell shell;
    private final Builtins builtins;

    CommandRunner(Shell shell) {
        this.shell = shell;
        this.builtins = new Builtins(shell);
    }

    /** Where a command's output goes. A null file means "wherever the pipeline sends it". */
    private record Outputs(File stdout, File stderr) { }

    RunningPipeline start(List<ParsedLine.Command> commands, boolean background) {
        int count = commands.size();
        Process[] processes = new Process[count];
        Outputs[] outputs = new Outputs[count];

        // Start the programs first, so that everything has a stdin to write to below.
        for (int i = 0; i < count; i++) {
            ParsedLine.Command command = commands.get(i);
            outputs[i] = openRedirections(command);
            if (outputs[i] != null && isProgram(command)) {
                processes[i] = spawn(command, outputs[i], i == 0, i == count - 1, background);
                if (processes[i] == null) {
                    outputs[i] = null; // spawn already complained, nothing left to run
                }
            }
        }

        // Only a lone foreground builtin can touch the shell itself, and it has
        // to run right here on the main thread for exit and cd to work.
        boolean inline = count == 1 && !background;
        Thread lastWorker = null;

        for (int i = 0; i < count; i++) {
            boolean hasNext = i + 1 < count;
            OutputStream nextStdin = hasNext && processes[i + 1] != null ? processes[i + 1].getOutputStream() : null;

            if (processes[i] != null) {
                InputStream output = processes[i].getInputStream();
                if (nextStdin != null) {
                    startDaemon(() -> pump(output, nextStdin));
                } else if (hasNext) {
                    // Builtins never read stdin. Closing this makes the writer get
                    // SIGPIPE, which is how `ls | type exit` stays quiet.
                    closeQuietly(output);
                }
                continue;
            }

            ParsedLine.Command command = commands.get(i);
            Outputs targets = outputs[i];
            OutputStream sink = nextStdin != null ? nextStdin
                    : hasNext ? OutputStream.nullOutputStream()
                    : null;
            if (inline) {
                runInternally(command, targets, sink, false);
            } else {
                Thread worker = startDaemon(() -> runInternally(command, targets, sink, true));
                if (!hasNext) {
                    lastWorker = worker;
                }
            }
        }

        List<Process> started = new ArrayList<>();
        for (Process process : processes) {
            if (process != null) {
                started.add(process);
            }
        }
        return new RunningPipeline(started, processes[count - 1], lastWorker);
    }

    private boolean isProgram(ParsedLine.Command command) {
        if (command.argv().isEmpty()) {
            return false;
        }
        String name = command.argv().get(0);
        return !Builtins.NAMES.contains(name) && builtins.locate(name) != null;
    }

    private Process spawn(ParsedLine.Command command, Outputs outputs, boolean first, boolean last, boolean background) {
        Redirect stdin = !first ? Redirect.PIPE : background ? Redirect.from(NO_INPUT) : Redirect.INHERIT;
        Redirect stdout = outputs.stdout != null ? Redirect.appendTo(outputs.stdout)
                : last ? Redirect.INHERIT
                : Redirect.PIPE;
        Redirect stderr = outputs.stderr != null ? Redirect.appendTo(outputs.stderr) : Redirect.INHERIT;

        try {
            // argv[0] stays as typed: the JDK searches PATH with it, and the
            // program sees its own short name just like under a real shell.
            return new ProcessBuilder(command.argv())
                    .directory(shell.workingDirectory().toFile())
                    .redirectInput(stdin)
                    .redirectOutput(stdout)
                    .redirectError(stderr)
                    .start();
        } catch (IOException e) {
            System.err.println(command.argv().get(0) + ": " + e.getMessage());
            return null;
        }
    }

    /**
     * Creates or truncates every redirection target up front, the way a shell
     * does before it runs anything. After that all writers can simply append,
     * so `cmd > f 2> f` doesn't have two streams overwriting each other.
     * Returns null, after printing why, if a target can't be opened.
     */
    private Outputs openRedirections(ParsedLine.Command command) {
        File stdout = null;
        File stderr = null;
        for (ParsedLine.Redirection redirection : command.redirections()) {
            File file = shell.resolvePath(redirection.target()).toFile();
            try (FileOutputStream ignored = new FileOutputStream(file, redirection.append())) {
                if (redirection.fd() == 2) {
                    stderr = file;
                } else {
                    stdout = file;
                }
            } catch (IOException e) {
                System.err.println(redirection.target() + ": " + describeOpenFailure(file));
                return null;
            }
        }
        return new Outputs(stdout, stderr);
    }

    private static String describeOpenFailure(File file) {
        if (file.isDirectory()) {
            return "Is a directory";
        }
        File parent = file.getAbsoluteFile().getParentFile();
        return parent != null && Files.isDirectory(parent.toPath()) ? "Permission denied" : "No such file or directory";
    }

    /** Runs a builtin, or reports an unknown command, which obeys 2> just the same. */
    private void runInternally(ParsedLine.Command command, Outputs outputs, OutputStream sink, boolean inSubshell) {
        if (outputs == null || command.argv().isEmpty()) {
            closeQuietly(sink);
            return;
        }

        List<String> argv = command.argv();
        String name = argv.get(0);
        PrintStream out = null;
        PrintStream err = null;
        try {
            out = outputs.stdout != null ? openForAppend(outputs.stdout)
                    : sink != null ? new PrintStream(sink, true, StandardCharsets.UTF_8)
                    : System.out;
            err = outputs.stderr != null ? openForAppend(outputs.stderr) : System.err;

            if (!Builtins.NAMES.contains(name)) {
                err.println(name + ": command not found");
            } else if (!(inSubshell && SHELL_ONLY.contains(name))) {
                builtins.run(argv, out, err);
            }
        } catch (IOException e) {
            System.err.println(name + ": " + e.getMessage());
        } finally {
            if (out != null && out != System.out) {
                out.close();
            }
            if (err != null && err != System.err) {
                err.close();
            }
            closeQuietly(sink);
        }
    }

    private static PrintStream openForAppend(File file) throws IOException {
        return new PrintStream(new FileOutputStream(file, true), true, StandardCharsets.UTF_8);
    }

    /** Moves bytes along as they arrive. `tail -f | head` can't wait for a full buffer. */
    private static void pump(InputStream from, OutputStream to) {
        try (from; to) {
            byte[] buffer = new byte[8192];
            int length;
            while ((length = from.read(buffer)) >= 0) {
                to.write(buffer, 0, length);
                to.flush();
            }
        } catch (IOException e) {
            // The reader has gone away. Leaving the block closes our end of the
            // writer's pipe, and it gets SIGPIPE the next time it writes.
        }
    }

    private static Thread startDaemon(Runnable task) {
        Thread thread = new Thread(task);
        thread.setDaemon(true);
        thread.start();
        return thread;
    }

    private static void closeQuietly(Closeable closeable) {
        if (closeable == null) {
            return;
        }
        try {
            closeable.close();
        } catch (IOException e) {
            // Nothing useful to do about a failed close.
        }
    }
}
