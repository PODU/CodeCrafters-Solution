import java.io.File;
import java.io.IOException;
import java.io.PrintStream;
import java.nio.file.Files;
import java.nio.file.NoSuchFileException;
import java.nio.file.Path;
import java.util.List;
import java.util.Map;
import java.util.Set;

final class Builtins {
    static final Set<String> NAMES =
            Set.of("cd", "complete", "declare", "echo", "exit", "history", "jobs", "pwd", "type");

    private final Shell shell;

    Builtins(Shell shell) {
        this.shell = shell;
    }

    void run(List<String> argv, PrintStream out, PrintStream err) {
        List<String> args = argv.subList(1, argv.size());
        switch (argv.get(0)) {
            case "cd" -> cd(args, err);
            case "complete" -> complete(args, out, err);
            case "declare" -> declare(args, out, err);
            case "echo" -> out.println(String.join(" ", args));
            case "exit" -> throw new ExitRequest(exitStatus(args));
            case "history" -> history(args, out, err);
            case "jobs" -> shell.jobs.listJobs(out);
            case "pwd" -> out.println(shell.workingDirectory());
            case "type" -> type(args, out, err);
            default -> throw new IllegalArgumentException(argv.get(0));
        }
    }

    private static int exitStatus(List<String> args) {
        if (args.isEmpty()) {
            return 0;
        }
        try {
            return Integer.parseInt(args.get(0));
        } catch (NumberFormatException e) {
            return 2;
        }
    }

    private void type(List<String> names, PrintStream out, PrintStream err) {
        for (String name : names) {
            String location;
            if (NAMES.contains(name)) {
                out.println(name + " is a shell builtin");
            } else if ((location = locate(name)) != null) {
                out.println(name + " is " + location);
            } else {
                err.println(name + ": not found");
            }
        }
    }

    /** Where running this name would land us: a path search, unless it already has a slash. */
    String locate(String name) {
        if (!name.contains("/")) {
            return PathSearch.findExecutable(name);
        }
        File file = shell.resolvePath(name).toFile();
        return PathSearch.isExecutableFile(file) ? file.getPath() : null;
    }

    private void cd(List<String> args, PrintStream err) {
        String target = args.isEmpty() ? shell.variable("HOME") : args.get(0);
        if (target == null) {
            err.println("cd: HOME not set");
            return;
        }

        // normalize() rather than toRealPath(), so that pwd shows the path the
        // user went through instead of wherever the symlinks ended up.
        Path directory = shell.resolvePath(target).normalize();
        if (Files.isDirectory(directory)) {
            shell.changeDirectory(directory);
        } else if (Files.exists(directory)) {
            err.println("cd: " + target + ": Not a directory");
        } else {
            err.println("cd: " + target + ": No such file or directory");
        }
    }

    private void history(List<String> args, PrintStream out, PrintStream err) {
        if (args.isEmpty()) {
            shell.history.print(out, Integer.MAX_VALUE);
            return;
        }

        String option = args.get(0);
        if (Set.of("-r", "-w", "-a").contains(option)) {
            historyFileOperation(option, args, err);
        } else if (option.equals("-c")) {
            shell.history.clear();
        } else {
            try {
                shell.history.print(out, Integer.parseUnsignedInt(option));
            } catch (NumberFormatException e) {
                err.println("history: " + option + ": numeric argument required");
            }
        }
    }

    private void historyFileOperation(String option, List<String> args, PrintStream err) {
        String file = args.size() > 1 ? args.get(1) : System.getenv("HISTFILE");
        if (file == null) {
            err.println("history: " + option + ": needs a file name");
            return;
        }

        Path path = shell.resolvePath(file);
        try {
            switch (option) {
                case "-r" -> shell.history.readFrom(path);
                case "-w" -> shell.history.writeTo(path);
                default -> shell.history.appendUnsavedTo(path);
            }
        } catch (NoSuchFileException e) {
            err.println("history: " + file + ": No such file or directory");
        } catch (IOException e) {
            err.println("history: " + file + ": " + e.getMessage());
        }
    }

    private void complete(List<String> args, PrintStream out, PrintStream err) {
        Map<String, String> scripts = shell.completionScripts;
        String option = args.isEmpty() ? "-p" : args.get(0);
        List<String> names = args.isEmpty() ? args : args.subList(1, args.size());

        switch (option) {
            case "-C" -> {
                if (names.size() < 2) {
                    err.println("complete: usage: complete -C script name [name ...]");
                    return;
                }
                for (String name : names.subList(1, names.size())) {
                    scripts.put(name, names.get(0));
                }
            }
            case "-r" -> {
                if (names.isEmpty()) {
                    scripts.clear();
                }
                names.forEach(scripts::remove);
            }
            case "-p" -> {
                if (names.isEmpty()) {
                    scripts.keySet().stream().sorted().forEach(name -> printCompletion(name, out, err));
                }
                names.forEach(name -> printCompletion(name, out, err));
            }
            default -> err.println("complete: " + option + ": invalid option");
        }
    }

    private void printCompletion(String name, PrintStream out, PrintStream err) {
        String script = shell.completionScripts.get(name);
        if (script == null) {
            err.println("complete: " + name + ": no completion specification");
        } else {
            out.println("complete -C '" + script + "' " + name);
        }
    }

    private void declare(List<String> args, PrintStream out, PrintStream err) {
        if (args.isEmpty() || args.equals(List.of("-p"))) {
            shell.variables.keySet().forEach(name -> describeVariable(name, out, err));
        } else if (args.get(0).equals("-p")) {
            args.subList(1, args.size()).forEach(name -> describeVariable(name, out, err));
        } else {
            args.forEach(assignment -> assignVariable(assignment, err));
        }
    }

    private void assignVariable(String assignment, PrintStream err) {
        int equals = assignment.indexOf('=');
        String name = equals < 0 ? assignment : assignment.substring(0, equals);
        if (!CommandParser.isValidName(name)) {
            err.println("declare: `" + assignment + "': not a valid identifier");
        } else if (equals >= 0) {
            shell.variables.put(name, assignment.substring(equals + 1));
        } else {
            shell.variables.putIfAbsent(name, null); // declared, but still has no value
        }
    }

    private void describeVariable(String name, PrintStream out, PrintStream err) {
        if (shell.variables.containsKey(name)) {
            String value = shell.variables.get(name);
            out.println("declare -- " + name + (value == null ? "" : "=\"" + escapeForDoubleQuotes(value) + "\""));
        } else if (System.getenv(name) != null) {
            out.println("declare -x " + name + "=\"" + escapeForDoubleQuotes(System.getenv(name)) + "\"");
        } else {
            err.println("declare: " + name + ": not found");
        }
    }

    private static String escapeForDoubleQuotes(String value) {
        return value.replaceAll("([\\\\\"$`])", "\\\\$1");
    }
}
