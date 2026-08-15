import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.Properties;

public class Main {
    private static final int PORT = 9092;
    private static final String DEFAULT_LOG_DIRECTORY = "/tmp/kraft-combined-logs";

    public static void main(String[] args) throws IOException {
        Path logDirectory = Path.of(DEFAULT_LOG_DIRECTORY);
        if (args.length > 0) {
            logDirectory = logDirectoryFrom(Path.of(args[0]));
        }
        new Broker(PORT, logDirectory).run();
    }

    /** Takes log.dirs from server.properties, the same place a real broker looks. */
    private static Path logDirectoryFrom(Path propertiesFile) throws IOException {
        Properties properties = new Properties();
        if (Files.isRegularFile(propertiesFile)) {
            try (var reader = Files.newBufferedReader(propertiesFile)) {
                properties.load(reader);
            }
        }
        // log.dirs can list several directories. We only ever use the first.
        String directories = properties.getProperty("log.dirs", DEFAULT_LOG_DIRECTORY);
        return Path.of(directories.split(",")[0].trim());
    }
}
