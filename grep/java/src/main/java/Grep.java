import java.io.BufferedOutputStream;
import java.io.FileDescriptor;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.PrintStream;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.NoSuchFileException;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.List;
import java.util.stream.Stream;

/** Runs a compiled pattern over stdin or files and prints what grep would. */
final class Grep {
    private static final String HIGHLIGHT_START = "\033[01;31m";
    private static final String HIGHLIGHT_END = "\033[m";

    static final class Options {
        boolean onlyMatching;
        boolean recursive;
        String color = "never";
    }

    private final Regex regex;
    private final Options options;
    private final boolean highlight;
    private final PrintStream out = new PrintStream(
            new BufferedOutputStream(new FileOutputStream(FileDescriptor.out)), false, StandardCharsets.UTF_8);

    private boolean matched;
    private boolean failed;

    Grep(Regex regex, Options options) {
        this.regex = regex;
        this.options = options;
        this.highlight = options.color.equals("always") || (options.color.equals("auto") && stdoutIsTerminal());
    }

    /** Returns grep's exit code: 0 if something matched, 1 if nothing did, 2 if something went wrong. */
    int run(List<String> files) {
        if (files.isEmpty() && options.recursive) {
            searchTree(Path.of("."), true);
        } else if (files.isEmpty()) {
            try {
                search(new String(System.in.readAllBytes(), StandardCharsets.UTF_8), null);
            } catch (IOException e) {
                error("(standard input): " + e.getMessage());
            }
        } else {
            boolean showNames = files.size() > 1;
            for (String file : files) {
                Path path = Path.of(file);
                if (Files.isDirectory(path)) {
                    if (options.recursive) {
                        searchTree(path, false);
                    } else {
                        error(file + ": Is a directory");
                    }
                } else {
                    searchFile(path, file, showNames);
                }
            }
        }

        out.flush();
        if (failed) {
            return 2;
        }
        return matched ? 0 : 1;
    }

    /** With -r, every match gets its file's path in front, even if only one file turns up. */
    private void searchTree(Path root, boolean fromCurrentDirectory) {
        try (Stream<Path> paths = Files.walk(root)) {
            for (Path path : paths.filter(Files::isRegularFile).sorted().toList()) {
                // Searching "." shows paths like grep does: fruits.txt, not ./fruits.txt.
                String name = fromCurrentDirectory ? root.relativize(path).toString() : path.toString();
                searchFile(path, name, true);
            }
        } catch (IOException e) {
            error(root + ": " + e.getMessage());
        }
    }

    private void searchFile(Path path, String name, boolean showName) {
        try {
            search(new String(Files.readAllBytes(path), StandardCharsets.UTF_8), showName ? name : null);
        } catch (NoSuchFileException e) {
            error(name + ": No such file or directory");
        } catch (IOException e) {
            error(name + ": " + e.getMessage());
        }
    }

    private void search(String content, String fileName) {
        String prefix = fileName == null ? "" : fileName + ":";
        for (String line : splitLines(content)) {
            if (regex.find(line, 0) == null) {
                continue;
            }
            matched = true;

            // grep ends lines with \n everywhere, so no println and its platform line separator.
            if (options.onlyMatching) {
                for (int[] match : matchesIn(line)) {
                    out.print(prefix + paint(line.substring(match[0], match[1])) + '\n');
                }
            } else if (highlight) {
                out.print(prefix + highlightMatches(line) + '\n');
            } else {
                out.print(prefix + line + '\n');
            }
        }
    }

    /**
     * Every non-overlapping match in the line, left to right. Empty matches are
     * skipped over, since there's nothing in them to print or colour.
     */
    private List<int[]> matchesIn(String line) {
        List<int[]> matches = new ArrayList<>();
        int from = 0;
        while (from <= line.length()) {
            int[] match = regex.find(line, from);
            if (match == null) {
                break;
            }
            if (match[1] == match[0]) {
                from = match[0] + 1;
            } else {
                matches.add(match);
                from = match[1];
            }
        }
        return matches;
    }

    private String highlightMatches(String line) {
        StringBuilder sb = new StringBuilder();
        int written = 0;
        for (int[] match : matchesIn(line)) {
            sb.append(line, written, match[0]).append(paint(line.substring(match[0], match[1])));
            written = match[1];
        }
        return sb.append(line.substring(written)).toString();
    }

    private String paint(String text) {
        return highlight ? HIGHLIGHT_START + text + HIGHLIGHT_END : text;
    }

    /** Lines split on \n. A newline at the very end finishes the last line rather than starting a new one. */
    private static List<String> splitLines(String content) {
        List<String> lines = new ArrayList<>();
        int start = 0;
        int newline;
        while ((newline = content.indexOf('\n', start)) >= 0) {
            lines.add(content.substring(start, newline));
            start = newline + 1;
        }
        // Completely empty input still counts as one empty line, so a pattern like \d? can match it.
        if (start < content.length() || content.isEmpty()) {
            lines.add(content.substring(start));
        }
        return lines;
    }

    private void error(String message) {
        out.flush();
        System.err.println("grep: " + message);
        failed = true;
    }

    /**
     * For --color=auto. Java can't ask isatty() about stdout directly, and
     * System.console() also cares about stdin, which is usually a pipe for grep.
     * On Linux, /proc says where stdout really goes.
     */
    private static boolean stdoutIsTerminal() {
        try {
            String target = Files.readSymbolicLink(Path.of("/proc/self/fd/1")).toString();
            return target.startsWith("/dev/pts/") || target.startsWith("/dev/tty");
        } catch (IOException | UnsupportedOperationException e) {
            return System.console() != null;
        }
    }
}
