import java.util.ArrayList;
import java.util.List;
import java.util.function.Function;

/**
 * Turns a line of text into commands, handling quotes, escapes, $VAR expansion
 * and the |, & and > operators in a single pass. Expansion has to happen here
 * because whether a value gets split into words depends on the quotes around it.
 */
final class CommandParser {

    static final class SyntaxError extends RuntimeException {
        final String token;

        SyntaxError(String token) {
            super(token, null, false, false);
            this.token = token;
        }
    }

    private final String input;
    private final Function<String, String> variables;
    private int pos;

    private final StringBuilder word = new StringBuilder();
    private boolean inWord;
    private boolean wordWasPlainText = true;

    private final List<ParsedLine.Command> commands = new ArrayList<>();
    private List<String> argv = new ArrayList<>();
    private List<ParsedLine.Redirection> redirections = new ArrayList<>();
    private boolean commandHasContent;

    // Set after we see something like 2>> and are waiting for the file name.
    private boolean expectingTarget;
    private int targetFd;
    private boolean targetAppends;

    private boolean background;

    private CommandParser(String input, Function<String, String> variables) {
        this.input = input;
        this.variables = variables;
    }

    static ParsedLine parse(String line, Function<String, String> variables) {
        return new CommandParser(line, variables).parse();
    }

    private ParsedLine parse() {
        while (pos < input.length()) {
            char c = input.charAt(pos);
            switch (c) {
                case '\'' -> readSingleQuoted();
                case '"' -> readDoubleQuoted();
                case '\\' -> readEscape();
                case '$' -> readExpansion(false);
                case '|' -> readPipe();
                case '&' -> readAmpersand();
                case '>' -> readRedirection();
                case '~' -> readTilde();
                default -> {
                    if (Character.isWhitespace(c)) {
                        endWord();
                    } else {
                        startWord();
                        word.append(c);
                    }
                    pos++;
                }
            }
        }

        endWord();
        if (expectingTarget) {
            throw new SyntaxError("newline");
        }
        if (commandHasContent) {
            endCommand();
        } else if (!commands.isEmpty()) {
            throw new SyntaxError("newline"); // the line ended right after a |
        }
        return new ParsedLine(commands, background);
    }

    private void readSingleQuoted() {
        startQuotedWord();
        int close = input.indexOf('\'', pos + 1);
        int end = close < 0 ? input.length() : close;
        word.append(input, pos + 1, end);
        pos = end + 1;
    }

    private void readDoubleQuoted() {
        startQuotedWord();
        pos++;
        while (pos < input.length() && input.charAt(pos) != '"') {
            char c = input.charAt(pos);
            if (c == '\\' && pos + 1 < input.length() && "\"\\$`\n".indexOf(input.charAt(pos + 1)) >= 0) {
                word.append(input.charAt(pos + 1));
                pos += 2;
            } else if (c == '$') {
                readExpansion(true);
            } else {
                word.append(c);
                pos++;
            }
        }
        pos++;
    }

    private void readEscape() {
        startQuotedWord();
        if (pos + 1 < input.length()) {
            word.append(input.charAt(pos + 1));
        }
        pos += 2;
    }

    /** Handles $NAME and ${NAME}. Anything else starting with $ is just a dollar sign. */
    private void readExpansion(boolean quoted) {
        int nameStart;
        int nameEnd;
        int next;
        if (pos + 1 < input.length() && input.charAt(pos + 1) == '{') {
            nameStart = pos + 2;
            nameEnd = input.indexOf('}', nameStart);
            next = nameEnd + 1;
        } else {
            nameStart = pos + 1;
            nameEnd = nameStart;
            while (nameEnd < input.length() && isNameChar(input.charAt(nameEnd))) {
                nameEnd++;
            }
            next = nameEnd;
        }

        if (nameEnd < 0 || !isValidName(input.substring(nameStart, nameEnd))) {
            if (!quoted) {
                startWord();
            }
            word.append('$');
            pos++;
            return;
        }

        String value = variables.apply(input.substring(nameStart, nameEnd));
        pos = next;
        wordWasPlainText = false;
        commandHasContent = true;
        if (value == null) {
            return; // an unset name adds nothing, not even an empty word
        }
        if (quoted) {
            word.append(value);
            return;
        }
        // Unquoted values get split on whitespace, like `a="x y"; ls $a` passing two args.
        for (char c : value.toCharArray()) {
            if (Character.isWhitespace(c)) {
                endWord();
            } else {
                startWord();
                word.append(c);
            }
        }
        wordWasPlainText = false;
    }

    private void readPipe() {
        endWord();
        if (expectingTarget || !commandHasContent) {
            throw new SyntaxError("|");
        }
        endCommand();
        pos++;
    }

    private void readAmpersand() {
        endWord();
        // There's no && or mid-line & here, so the only legal spot is the very end.
        if (expectingTarget || !commandHasContent || !input.substring(pos + 1).isBlank()) {
            throw new SyntaxError("&");
        }
        background = true;
        pos = input.length();
    }

    private void readRedirection() {
        int fd = 1;
        // The 2 in `cmd 2> file` arrives as an ordinary word, so claim it here.
        // `cmd "2"> file` and `cmd a2> file` must stay as normal arguments.
        if (inWord && wordWasPlainText && (word.toString().equals("1") || word.toString().equals("2"))) {
            fd = word.charAt(0) - '0';
            word.setLength(0);
            inWord = false;
        }
        endWord();
        if (expectingTarget) {
            throw new SyntaxError(">");
        }

        boolean append = pos + 1 < input.length() && input.charAt(pos + 1) == '>';
        pos += append ? 2 : 1;
        expectingTarget = true;
        targetFd = fd;
        targetAppends = append;
        commandHasContent = true;
    }

    private void readTilde() {
        boolean standsAlone = pos + 1 == input.length()
                || input.charAt(pos + 1) == '/'
                || Character.isWhitespace(input.charAt(pos + 1));
        String home = variables.apply("HOME");
        if (!inWord && standsAlone && home != null) {
            startQuotedWord();
            word.append(home);
        } else {
            startWord();
            word.append('~');
        }
        pos++;
    }

    private void startWord() {
        if (!inWord) {
            inWord = true;
            wordWasPlainText = true;
        }
        commandHasContent = true;
    }

    private void startQuotedWord() {
        startWord();
        wordWasPlainText = false;
    }

    private void endWord() {
        if (!inWord) {
            return;
        }
        if (expectingTarget) {
            redirections.add(new ParsedLine.Redirection(targetFd, word.toString(), targetAppends));
            expectingTarget = false;
        } else {
            argv.add(word.toString());
        }
        word.setLength(0);
        inWord = false;
    }

    private void endCommand() {
        commands.add(new ParsedLine.Command(argv, redirections));
        argv = new ArrayList<>();
        redirections = new ArrayList<>();
        commandHasContent = false;
    }

    private static boolean isNameChar(char c) {
        return c == '_' || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9');
    }

    static boolean isValidName(String name) {
        if (name.isEmpty() || Character.isDigit(name.charAt(0))) {
            return false;
        }
        return name.chars().allMatch(c -> isNameChar((char) c));
    }
}
