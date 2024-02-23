import java.io.IOException;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Objects;
import java.util.Set;

/** Routes each command to its handler, after the checks that apply to all of them. */
final class Commands {

    interface Handler {
        /** Returns the encoded reply, or null when nothing should be sent back. */
        byte[] run(Client client, List<String> args);
    }

    /** These change data, so they get copied to replicas and the AOF. */
    private static final Set<String> WRITES = Set.of(
            "SET", "DEL", "INCR", "RPUSH", "LPUSH", "LPOP", "XADD",
            "ZADD", "ZREM", "GEOADD", "SETBIT", "BITOP");

    private static final Set<String> ALLOWED_WHILE_SUBSCRIBED = Set.of(
            "SUBSCRIBE", "UNSUBSCRIBE", "PSUBSCRIBE", "PUNSUBSCRIBE", "PING", "QUIT", "RESET");

    final Database db;
    final Config config;
    final Acl acl = new Acl();
    final Replication replication;
    private final PubSub pubSub = new PubSub();
    private final Map<String, Handler> handlers = new HashMap<>();
    private Aof aof;

    // While replaying the AOF, writes must not be appended to it all over again.
    private boolean replaying;

    Commands(Database db, Config config) {
        this.db = db;
        this.config = config;
        this.replication = new Replication(db, config);

        new ServerCommands(config, replication).register(handlers);
        new StringCommands(db).register(handlers);
        new BitmapCommands(db).register(handlers);
        new ListCommands(db, this::recordWrite).register(handlers);
        new StreamCommands(db).register(handlers);
        new SortedSetCommands(db).register(handlers);
        new GeoCommands(db).register(handlers);
        pubSub.register(handlers);
        acl.register(handlers);
        replication.register(handlers);
    }

    /** Loads the AOF when it's switched on, and the RDB snapshot otherwise. */
    void restorePersistedData() throws IOException {
        if (config.appendOnly()) {
            Client replayer = new Client(null, true);
            replaying = true;
            aof = Aof.open(config, command -> {
                synchronized (db) {
                    execute(replayer, command);
                }
            });
            replaying = false;
        } else {
            synchronized (db) {
                Rdb.load(Path.of(config.get("dir"), config.get("dbfilename")), db);
            }
        }
    }

    void loadSnapshot(byte[] snapshot) throws IOException {
        synchronized (db) {
            Rdb.load(snapshot, db);
        }
    }

    byte[] handle(Client client, List<String> args) {
        String name = args.get(0).toUpperCase(Locale.ROOT);

        if (!client.authenticated && !name.equals("AUTH")) {
            return Resp.error("NOAUTH Authentication required.");
        }
        if (client.isSubscribed() && !ALLOWED_WHILE_SUBSCRIBED.contains(name)) {
            return Resp.error("ERR Can't execute '" + args.get(0).toLowerCase(Locale.ROOT)
                    + "': only (P|S)SUBSCRIBE / (P|S)UNSUBSCRIBE / PING / QUIT / RESET are allowed in this context");
        }

        switch (name) {
            case "MULTI":
                if (client.inTransaction()) {
                    return Resp.error("ERR MULTI calls can not be nested");
                }
                client.queuedCommands = new ArrayList<>();
                client.transactionRejected = false;
                return Resp.OK;
            case "EXEC":
                return exec(client);
            case "DISCARD":
                if (!client.inTransaction()) {
                    return Resp.error("ERR DISCARD without MULTI");
                }
                client.queuedCommands = null;
                client.watchedVersions.clear();
                return Resp.OK;
            case "WATCH":
                return watch(client, args);
            case "UNWATCH":
                client.watchedVersions.clear();
                return Resp.OK;
            default:
                break;
        }

        if (client.inTransaction()) {
            if (!handlers.containsKey(name)) {
                // Redis refuses the whole transaction once a command in it can't even be queued.
                client.transactionRejected = true;
                return Resp.error("ERR unknown command '" + args.get(0) + "'");
            }
            client.queuedCommands.add(args);
            return Resp.simple("QUEUED");
        }
        synchronized (db) {
            return execute(client, args);
        }
    }

    /** Commands from our master: no auth, no transactions, and the caller decides what to reply. */
    void executeFromMaster(Client master, List<String> args) {
        synchronized (db) {
            execute(master, args);
        }
    }

    void disconnected(Client client) {
        synchronized (db) {
            pubSub.unsubscribeAll(client);
            replication.forget(client);
        }
    }

    private byte[] watch(Client client, List<String> args) {
        if (client.inTransaction()) {
            return Resp.error("ERR WATCH inside MULTI is not allowed");
        }
        if (args.size() < 2) {
            return Resp.error("ERR wrong number of arguments for 'watch' command");
        }
        synchronized (db) {
            for (String key : args.subList(1, args.size())) {
                client.watchedVersions.put(key, db.version(key));
            }
        }
        return Resp.OK;
    }

    private byte[] exec(Client client) {
        if (!client.inTransaction()) {
            return Resp.error("ERR EXEC without MULTI");
        }
        List<List<String>> queued = client.queuedCommands;
        client.queuedCommands = null;
        if (client.transactionRejected) {
            client.watchedVersions.clear();
            return Resp.error("EXECABORT Transaction discarded because of previous errors.");
        }

        synchronized (db) {
            // Any change to a watched key since WATCH, even setting it back to the
            // same value, means the transaction was built on stale data.
            boolean stale = client.watchedVersions.entrySet().stream()
                    .anyMatch(watched -> db.version(watched.getKey()) != watched.getValue());
            client.watchedVersions.clear();
            if (stale) {
                return Resp.NULL_ARRAY;
            }

            List<byte[]> replies = new ArrayList<>();
            for (List<String> command : queued) {
                replies.add(Objects.requireNonNullElse(execute(client, command), Resp.NULL_BULK));
            }
            return Resp.array(replies);
        }
    }

    /** Runs a single command. The caller must hold the database lock. */
    private byte[] execute(Client client, List<String> args) {
        String name = args.get(0).toUpperCase(Locale.ROOT);
        Handler handler = handlers.get(name);
        if (handler == null) {
            return Resp.error("ERR unknown command '" + args.get(0) + "'");
        }

        byte[] reply;
        try {
            reply = handler.run(client, args);
        } catch (CommandError e) {
            return Resp.error(e.getMessage());
        } catch (IndexOutOfBoundsException e) {
            return Resp.error("ERR wrong number of arguments for '" + name.toLowerCase(Locale.ROOT) + "' command");
        } catch (NumberFormatException e) {
            return Resp.error("ERR value is not an integer or out of range");
        }

        if (WRITES.contains(name) && !Resp.isError(reply)) {
            recordWrite(args);
        }
        return reply;
    }

    /** Hands a write to the AOF and to any replicas. */
    private void recordWrite(List<String> command) {
        if (replaying) {
            return;
        }
        if (aof != null) {
            aof.append(command);
        }
        replication.propagate(command);
    }
}
