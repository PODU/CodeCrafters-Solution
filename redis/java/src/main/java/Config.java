import java.nio.file.Path;
import java.util.LinkedHashMap;
import java.util.Map;

/** Startup settings. Anything passed as --name value lands here and can be read back with CONFIG GET. */
final class Config {
    private final Map<String, String> values = new LinkedHashMap<>();

    private Config() {
        values.put("port", "6379");
        values.put("dir", Path.of("").toAbsolutePath().toString());
        values.put("dbfilename", "dump.rdb");
        values.put("appendonly", "no");
        values.put("appenddirname", "appendonlydir");
        values.put("appendfilename", "appendonly.aof");
        values.put("appendfsync", "everysec");
    }

    static Config fromArgs(String[] args) {
        Config config = new Config();
        for (int i = 0; i + 1 < args.length; i += 2) {
            if (args[i].startsWith("--")) {
                config.values.put(args[i].substring(2).toLowerCase(), args[i + 1]);
            }
        }
        return config;
    }

    /** Null for settings we've never heard of. */
    String get(String name) {
        return values.get(name.toLowerCase());
    }

    int port() {
        return Integer.parseInt(values.get("port"));
    }

    boolean appendOnly() {
        return "yes".equalsIgnoreCase(values.get("appendonly"));
    }

    /** "host port" when we're a replica, otherwise null. */
    String replicaOf() {
        return values.get("replicaof");
    }
}
