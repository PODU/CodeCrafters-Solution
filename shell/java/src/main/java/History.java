import java.io.IOException;
import java.io.PrintStream;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.StandardOpenOption;
import java.util.ArrayList;
import java.util.List;

final class History {
    private final List<String> entries = new ArrayList<>();

    // Entries before this index are already on disk, so `history -a` skips them.
    private int savedCount;

    void add(String line) {
        entries.add(line);
    }

    int size() {
        return entries.size();
    }

    String get(int index) {
        return entries.get(index);
    }

    void clear() {
        entries.clear();
        savedCount = 0;
    }

    /** Prints the most recent entries, numbered from 1 over the whole history. */
    void print(PrintStream out, int limit) {
        int start = Math.max(0, entries.size() - limit);
        for (int i = start; i < entries.size(); i++) {
            out.printf("%5d  %s%n", i + 1, entries.get(i));
        }
    }

    void readFrom(Path file) throws IOException {
        for (String line : Files.readAllLines(file, StandardCharsets.UTF_8)) {
            if (!line.isBlank()) {
                entries.add(line);
            }
        }
    }

    void writeTo(Path file) throws IOException {
        Files.write(file, entries, StandardCharsets.UTF_8);
        savedCount = entries.size();
    }

    void appendUnsavedTo(Path file) throws IOException {
        List<String> unsaved = entries.subList(savedCount, entries.size());
        Files.write(file, unsaved, StandardCharsets.UTF_8, StandardOpenOption.CREATE, StandardOpenOption.APPEND);
        savedCount = entries.size();
    }

    /** A missing or unreadable HISTFILE just means starting with no history. */
    void loadAtStartup(Path file) {
        try {
            readFrom(file);
            savedCount = entries.size();
        } catch (IOException e) {
            // Normal on a first run. The file gets created on the way out.
        }
    }

    /** We're already on the way out here, so there's nobody to tell about a failure. */
    void appendUnsavedQuietly(Path file) {
        try {
            appendUnsavedTo(file);
        } catch (IOException e) {
            // Losing this session's history isn't worth a noisy exit.
        }
    }
}
