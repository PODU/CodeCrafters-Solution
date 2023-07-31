import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.time.ZoneId;
import java.time.ZonedDateTime;
import java.util.List;

/** Commit objects are plain text: headers, a blank line, then the message. */
final class Commits {
    private static final String AUTHOR = "CodeCrafters Java <java@codecrafters.io>";

    private Commits() { }

    static String commit(Repository repository, String tree, List<String> parents, String message) throws IOException {
        StringBuilder text = new StringBuilder("tree ").append(tree).append('\n');
        for (String parent : parents) {
            text.append("parent ").append(parent).append('\n');
        }
        String when = timestamp();
        text.append("author ").append(AUTHOR).append(' ').append(when).append('\n')
                .append("committer ").append(AUTHOR).append(' ').append(when).append('\n')
                .append('\n')
                .append(message);
        if (text.charAt(text.length() - 1) != '\n') {
            text.append('\n'); // git always ends the message with a newline
        }
        return repository.write("commit", text.toString().getBytes(StandardCharsets.UTF_8));
    }

    /** The tree a commit points to, from its first line: "tree <hash>". */
    static String treeOf(Repository repository, String commitHash) throws IOException {
        Repository.GitObject commit = repository.read(commitHash);
        if (!commit.type().equals("commit")) {
            throw new IOException(commitHash + " is a " + commit.type() + ", not a commit");
        }
        String firstLine = new String(commit.content(), StandardCharsets.UTF_8).lines().findFirst().orElse("");
        return firstLine.substring("tree ".length()).trim();
    }

    /** Seconds since the epoch and the local UTC offset, like "1700000000 +0530". */
    private static String timestamp() {
        ZonedDateTime now = ZonedDateTime.now(ZoneId.systemDefault());
        int offsetMinutes = now.getOffset().getTotalSeconds() / 60;
        char sign = offsetMinutes < 0 ? '-' : '+';
        offsetMinutes = Math.abs(offsetMinutes);
        return now.toEpochSecond() + " " + sign + String.format("%02d%02d", offsetMinutes / 60, offsetMinutes % 60);
    }
}
