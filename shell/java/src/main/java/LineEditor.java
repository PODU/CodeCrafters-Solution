import java.io.ByteArrayOutputStream;
import java.io.FileDescriptor;
import java.io.FileInputStream;
import java.io.IOException;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;

/** A small stand-in for readline: typing, cursor keys, history and TAB completion. */
final class LineEditor {
    private static final char BELL = '\u0007';
    private static final String CLEAR_LINE = "\r\u001b[K";

    private static final int CTRL_A = 1;
    private static final int CTRL_C = 3;
    private static final int CTRL_D = 4;
    private static final int CTRL_E = 5;
    private static final int BACKSPACE = 8;
    private static final int TAB = 9;
    private static final int NEWLINE = 10;
    private static final int RETURN = 13;
    private static final int CTRL_U = 21;
    private static final int ESCAPE = 27;
    private static final int DELETE = 127;

    private final Terminal terminal;
    private final History history;
    private final Completer completer;

    // Read straight from the descriptor, one byte at a time. System.in buffers, and
    // that could swallow input meant for the program the user is about to run.
    private final InputStream in = new FileInputStream(FileDescriptor.in);

    private final StringBuilder line = new StringBuilder();
    private String prompt;
    private int cursor;
    private int historyPosition;
    private String unfinishedLine;

    LineEditor(Terminal terminal, History history, Completer completer) {
        this.terminal = terminal;
        this.history = history;
        this.completer = completer;
    }

    /** Returns the next line, or null at end of input. */
    String readLine(String prompt) throws IOException {
        if (!terminal.isInteractive()) {
            System.out.print(prompt);
            return readPlainLine();
        }

        // Go raw before showing the prompt. Anyone who starts typing the moment
        // they see it must not get echoed by the terminal behind our back.
        terminal.enterRawMode();
        try {
            System.out.print(prompt);
            return edit(prompt);
        } finally {
            terminal.leaveRawMode();
        }
    }

    private String readPlainLine() throws IOException {
        ByteArrayOutputStream bytes = new ByteArrayOutputStream();
        int key;
        while ((key = in.read()) != NEWLINE) {
            if (key < 0) {
                return bytes.size() == 0 ? null : bytes.toString(StandardCharsets.UTF_8);
            }
            if (key != RETURN) {
                bytes.write(key);
            }
        }
        return bytes.toString(StandardCharsets.UTF_8);
    }

    private String edit(String prompt) throws IOException {
        this.prompt = prompt;
        line.setLength(0);
        cursor = 0;
        historyPosition = history.size();
        unfinishedLine = "";
        boolean previousKeyWasTab = false;

        while (true) {
            int key = in.read();
            boolean isTab = key == TAB;

            switch (key) {
                case -1 -> {
                    return line.isEmpty() ? null : line.toString();
                }
                case NEWLINE, RETURN -> {
                    System.out.print("\n");
                    return line.toString();
                }
                case TAB -> complete(previousKeyWasTab);
                case BACKSPACE, DELETE -> deleteBeforeCursor();
                case ESCAPE -> handleEscapeSequence();
                case CTRL_A -> moveCursorTo(0);
                case CTRL_E -> moveCursorTo(line.length());
                case CTRL_U -> {
                    line.delete(0, cursor);
                    cursor = 0;
                    redraw();
                }
                case CTRL_C -> {
                    System.out.print("^C\n" + prompt);
                    line.setLength(0);
                    cursor = 0;
                }
                case CTRL_D -> {
                    if (line.isEmpty()) {
                        System.out.print("\n");
                        return null;
                    }
                    deleteAtCursor();
                }
                default -> {
                    if (key >= 0x20) {
                        insert(readCharacter(key));
                    }
                }
            }
            previousKeyWasTab = isTab;
        }
    }

    /** Non-ASCII characters arrive as several bytes, and the first says how many follow. */
    private String readCharacter(int firstByte) throws IOException {
        int extraBytes = firstByte >= 0xF0 ? 3 : firstByte >= 0xE0 ? 2 : firstByte >= 0xC0 ? 1 : 0;
        byte[] bytes = new byte[extraBytes + 1];
        bytes[0] = (byte) firstByte;
        for (int i = 1; i <= extraBytes; i++) {
            bytes[i] = (byte) in.read();
        }
        return new String(bytes, StandardCharsets.UTF_8);
    }

    private void handleEscapeSequence() throws IOException {
        // A lone ESC press has nothing after it. Blocking here would eat the next key.
        if (in.available() == 0 || in.read() != '[') {
            return;
        }
        int code = in.read();
        switch (code) {
            case 'A' -> showOlderHistory();
            case 'B' -> showNewerHistory();
            case 'C' -> moveCursorTo(Math.min(cursor + 1, line.length()));
            case 'D' -> moveCursorTo(Math.max(cursor - 1, 0));
            case 'H' -> moveCursorTo(0);
            case 'F' -> moveCursorTo(line.length());
            case '3' -> {
                in.read(); // the ~ that ends the Delete key's sequence
                deleteAtCursor();
            }
            default -> { }
        }
    }

    private void showOlderHistory() {
        if (historyPosition == 0) {
            return;
        }
        if (historyPosition == history.size()) {
            unfinishedLine = line.toString();
        }
        historyPosition--;
        replaceLine(history.get(historyPosition));
    }

    private void showNewerHistory() {
        if (historyPosition == history.size()) {
            return;
        }
        historyPosition++;
        replaceLine(historyPosition == history.size() ? unfinishedLine : history.get(historyPosition));
    }

    private void complete(boolean secondTabInARow) {
        Completer.Completion completion = completer.complete(line.toString(), cursor);

        if (completion.replacement() != null) {
            line.replace(completion.wordStart(), cursor, completion.replacement());
            cursor = completion.wordStart() + completion.replacement().length();
            redraw();
        } else if (secondTabInARow && !completion.choices().isEmpty()) {
            System.out.print("\n" + String.join("  ", completion.choices()) + "\n");
            redraw();
        } else {
            System.out.print(BELL);
        }
    }

    private void insert(String text) {
        line.insert(cursor, text);
        cursor += text.length();
        String rest = line.substring(cursor);
        System.out.print(text + rest + moveLeft(rest.length()));
    }

    private void deleteBeforeCursor() {
        if (cursor > 0) {
            line.deleteCharAt(--cursor);
            String rest = line.substring(cursor);
            System.out.print("\b" + rest + " " + moveLeft(rest.length() + 1));
        }
    }

    private void deleteAtCursor() {
        if (cursor < line.length()) {
            line.deleteCharAt(cursor);
            String rest = line.substring(cursor);
            System.out.print(rest + " " + moveLeft(rest.length() + 1));
        }
    }

    private void moveCursorTo(int position) {
        if (position < cursor) {
            System.out.print(moveLeft(cursor - position));
        } else if (position > cursor) {
            System.out.print("\u001b[" + (position - cursor) + "C");
        }
        cursor = position;
    }

    private void replaceLine(String text) {
        line.setLength(0);
        line.append(text);
        cursor = line.length();
        redraw();
    }

    private void redraw() {
        System.out.print(CLEAR_LINE + prompt + line + moveLeft(line.length() - cursor));
    }

    private static String moveLeft(int columns) {
        return columns == 0 ? "" : "\u001b[" + columns + "D";
    }
}
