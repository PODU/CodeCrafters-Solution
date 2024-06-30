import java.io.File;
import java.io.IOException;
import java.lang.ProcessBuilder.Redirect;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.List;
import java.util.TreeMap;
import java.util.TreeSet;

/** Decides what pressing TAB should do. Showing the result is the line editor's job. */
final class Completer {
    private static final String CHARS_TO_ESCAPE = " \t'\"\\$&|<>;()*?#`!";

    /**
     * replacement is the new text for line[wordStart, cursor], or null if there's
     * nothing to insert. In that case choices holds what the user could pick from,
     * and it's empty when nothing matched at all.
     */
    record Completion(int wordStart, String replacement, List<String> choices) { }

    private final Shell shell;

    Completer(Shell shell) {
        this.shell = shell;
    }

    Completion complete(String line, int cursor) {
        WordUnderCursor word = WordUnderCursor.scan(line.substring(0, cursor));

        if (word.inCommandPosition() && !word.text.contains("/")) {
            return completeCommand(word);
        }
        String script = word.afterRedirection ? null : shell.completionScripts.get(word.command());
        if (script != null && !word.inCommandPosition()) {
            return completeFromScript(script, word, line, cursor);
        }
        return completeFilename(word);
    }

    private Completion completeCommand(WordUnderCursor word) {
        TreeSet<String> names = new TreeSet<>(PathSearch.executablesStartingWith(word.text));
        for (String builtin : Builtins.NAMES) {
            if (builtin.startsWith(word.text)) {
                names.add(builtin);
            }
        }

        TreeMap<String, Boolean> candidates = new TreeMap<>();
        names.forEach(name -> candidates.put(name, false));
        return choose(word, "", candidates, true);
    }

    private Completion completeFilename(WordUnderCursor word) {
        int slash = word.text.lastIndexOf('/');
        String directoryPart = word.text.substring(0, slash + 1);
        String prefix = word.text.substring(slash + 1);

        File[] entries = directoryToSearch(directoryPart).listFiles((dir, name) -> name.startsWith(prefix));
        TreeMap<String, Boolean> candidates = new TreeMap<>();
        if (entries != null) {
            for (File entry : entries) {
                candidates.put(entry.getName(), entry.isDirectory());
            }
        }
        return choose(word, directoryPart, candidates, true);
    }

    private File directoryToSearch(String directoryPart) {
        String home = shell.variable("HOME");
        if (directoryPart.startsWith("~/") && home != null) {
            return new File(home, directoryPart.substring(2));
        }
        return shell.resolvePath(directoryPart).toFile();
    }

    private Completion completeFromScript(String script, WordUnderCursor word, String line, int cursor) {
        TreeMap<String, Boolean> candidates = new TreeMap<>();
        for (String candidate : runCompletionScript(script, word, line, cursor)) {
            if (!candidate.isBlank()) {
                candidates.put(candidate, false);
            }
        }
        // Scripts answer with exact text, so it goes in as is, with no escaping.
        return choose(word, "", candidates, false);
    }

    private List<String> runCompletionScript(String script, WordUnderCursor word, String line, int cursor) {
        // bash's calling convention: the command name, the word being completed and
        // the word before it. For `git <TAB>`, that word before it is `git` itself.
        ProcessBuilder builder = new ProcessBuilder(script, word.command(), word.text, word.previous())
                .directory(shell.workingDirectory().toFile())
                .redirectInput(Redirect.from(CommandRunner.NO_INPUT))
                .redirectError(Redirect.DISCARD);
        builder.environment().put("COMP_LINE", line);
        int cursorInBytes = line.substring(0, cursor).getBytes(StandardCharsets.UTF_8).length;
        builder.environment().put("COMP_POINT", Integer.toString(cursorInBytes));

        try {
            Process process = builder.start();
            String output = new String(process.getInputStream().readAllBytes(), StandardCharsets.UTF_8);
            process.waitFor();
            return output.lines().toList();
        } catch (IOException e) {
            return List.of(); // a broken script is the same as having no suggestions
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
            return List.of();
        }
    }

    /**
     * The shared rules for every kind of completion: one match gets completed in
     * full, several matches get completed as far as they agree, and otherwise the
     * user has a choice to make. candidates maps each name to "is it a directory".
     */
    private static Completion choose(WordUnderCursor word, String directoryPart,
                                     TreeMap<String, Boolean> candidates, boolean escape) {
        if (candidates.isEmpty()) {
            return new Completion(word.start, null, List.of());
        }

        if (candidates.size() == 1) {
            String name = candidates.firstKey();
            String ending = candidates.get(name) ? "/" : " ";
            return new Completion(word.start, render(directoryPart + name, escape) + ending, List.of());
        }

        String typedPrefix = word.text.substring(directoryPart.length());
        String common = commonPrefix(candidates.firstKey(), candidates.lastKey());
        if (common.length() > typedPrefix.length() && common.startsWith(typedPrefix)) {
            return new Completion(word.start, render(directoryPart + common, escape), List.of());
        }

        List<String> choices = new ArrayList<>();
        candidates.forEach((name, isDirectory) -> choices.add(isDirectory ? name + "/" : name));
        return new Completion(word.start, null, choices);
    }

    // In sorted order the first and last strings differ the most,
    // so whatever those two share is shared by everything in between.
    private static String commonPrefix(String first, String last) {
        int length = 0;
        while (length < first.length() && length < last.length() && first.charAt(length) == last.charAt(length)) {
            length++;
        }
        return first.substring(0, length);
    }

    private static String render(String text, boolean escape) {
        if (!escape) {
            return text;
        }
        StringBuilder escaped = new StringBuilder();
        for (char c : text.toCharArray()) {
            if (CHARS_TO_ESCAPE.indexOf(c) >= 0) {
                escaped.append('\\');
            }
            escaped.append(c);
        }
        return escaped.toString();
    }

    /** Works out which word the cursor is on, reading quotes and escapes along the way. */
    private static final class WordUnderCursor {
        final List<String> earlierWords = new ArrayList<>();
        String text = "";
        int start;
        boolean afterRedirection;

        static WordUnderCursor scan(String beforeCursor) {
            WordUnderCursor result = new WordUnderCursor();
            StringBuilder current = new StringBuilder();
            char quote = 0;

            for (int i = 0; i < beforeCursor.length(); i++) {
                char c = beforeCursor.charAt(i);
                boolean hasNext = i + 1 < beforeCursor.length();

                if (quote == '\'') {
                    if (c == '\'') quote = 0; else current.append(c);
                } else if (quote == '"') {
                    if (c == '"') {
                        quote = 0;
                    } else if (c == '\\' && hasNext && "\"\\$`".indexOf(beforeCursor.charAt(i + 1)) >= 0) {
                        current.append(beforeCursor.charAt(++i));
                    } else {
                        current.append(c);
                    }
                } else if (c == '\'' || c == '"') {
                    quote = c;
                } else if (c == '\\' && hasNext) {
                    current.append(beforeCursor.charAt(++i));
                } else if (Character.isWhitespace(c)) {
                    result.finishWord(current, i + 1);
                } else if (c == '|' || c == '&') {
                    result.finishWord(current, i + 1);
                    result.earlierWords.clear(); // a new command starts after this
                    result.afterRedirection = false;
                } else if (c == '>') {
                    result.finishWord(current, i + 1);
                    result.afterRedirection = true;
                } else {
                    current.append(c);
                }
            }
            result.text = current.toString();
            return result;
        }

        private void finishWord(StringBuilder current, int nextWordStart) {
            if (!current.isEmpty()) {
                if (!afterRedirection) {
                    earlierWords.add(current.toString());
                }
                afterRedirection = false;
                current.setLength(0);
            }
            start = nextWordStart;
        }

        boolean inCommandPosition() {
            return earlierWords.isEmpty() && !afterRedirection;
        }

        String command() {
            return earlierWords.isEmpty() ? "" : earlierWords.get(0);
        }

        String previous() {
            return earlierWords.isEmpty() ? "" : earlierWords.get(earlierWords.size() - 1);
        }
    }
}
