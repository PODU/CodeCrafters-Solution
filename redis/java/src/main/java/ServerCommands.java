import java.util.ArrayList;
import java.util.List;
import java.util.Map;

/** Commands about the server itself rather than any data. */
final class ServerCommands {
    private final Config config;
    private final Replication replication;

    ServerCommands(Config config, Replication replication) {
        this.config = config;
        this.replication = replication;
    }

    void register(Map<String, Commands.Handler> handlers) {
        handlers.put("PING", this::ping);
        handlers.put("ECHO", (client, args) -> Resp.bulk(args.get(1)));
        handlers.put("CONFIG", this::config);
        handlers.put("INFO", (client, args) -> Resp.bulk(replication.info()));
        // redis-cli asks for command docs when it connects. An empty answer keeps it happy.
        handlers.put("COMMAND", (client, args) -> Resp.EMPTY_ARRAY);
    }

    private byte[] ping(Client client, List<String> args) {
        if (client.isSubscribed()) {
            return Resp.bulkArray(List.of("pong", args.size() > 1 ? args.get(1) : ""));
        }
        return args.size() > 1 ? Resp.bulk(args.get(1)) : Resp.simple("PONG");
    }

    private byte[] config(Client client, List<String> args) {
        if (!args.get(1).equalsIgnoreCase("GET")) {
            throw new CommandError("ERR CONFIG subcommand '" + args.get(1) + "' isn't supported");
        }
        List<String> pairs = new ArrayList<>();
        for (String name : args.subList(2, args.size())) {
            String value = config.get(name);
            if (value != null) {
                pairs.add(name);
                pairs.add(value);
            }
        }
        return Resp.bulkArray(pairs);
    }
}
