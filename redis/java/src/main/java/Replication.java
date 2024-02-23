import java.util.ArrayList;
import java.util.Base64;
import java.util.List;
import java.util.Locale;
import java.util.Map;

/** The master's side of replication: handshakes, forwarding writes, and WAIT. */
final class Replication {
    private static final String REPLICATION_ID = "8371b4fb1155b71f4a04d3e1bc3e18c4a990aeeb";

    // A snapshot of an empty database, sent to every new replica. Taken from real Redis 7.2.
    private static final byte[] EMPTY_SNAPSHOT = Base64.getDecoder().decode(
            "UkVESVMwMDEx+glyZWRpcy12ZXIFNy4yLjD6CnJlZGlzLWJpdHPAQPoFY3RpbWXCbQi8ZfoIdXNlZC1tZW3CsMQQAPoIYW9mLWJhc2XAAP/wbjv+wP9aog==");

    private static final byte[] GET_ACK = Resp.bulkArray(List.of("REPLCONF", "GETACK", "*"));

    private final Database db;
    private final boolean isReplica;
    private final List<Client> replicas = new ArrayList<>();

    /** How many bytes we've streamed to replicas since starting up. */
    private long offset;

    Replication(Database db, Config config) {
        this.db = db;
        this.isReplica = config.replicaOf() != null;
    }

    void register(Map<String, Commands.Handler> handlers) {
        handlers.put("REPLCONF", this::replconf);
        handlers.put("PSYNC", this::psync);
        handlers.put("WAIT", this::waitForReplicas);
    }

    String info() {
        return "# Replication\r\n"
                + "role:" + (isReplica ? "slave" : "master") + "\r\n"
                + "connected_slaves:" + replicas.size() + "\r\n"
                + "master_replid:" + REPLICATION_ID + "\r\n"
                + "master_repl_offset:" + offset + "\r\n";
    }

    private byte[] replconf(Client client, List<String> args) {
        if (args.get(1).equalsIgnoreCase("ACK")) {
            // A replica answering our GETACK. WAIT might be waiting for exactly this.
            client.acknowledgedOffset = Long.parseLong(args.get(2));
            db.notifyAll();
            return null;
        }
        return Resp.OK; // listening-port and capa are only informational
    }

    /** We always do a full resync: say so, then send the whole (empty) snapshot. */
    private byte[] psync(Client client, List<String> args) {
        replicas.add(client);
        return Resp.concat(
                Resp.simple("FULLRESYNC " + REPLICATION_ID + " " + offset),
                Resp.bytes("$" + EMPTY_SNAPSHOT.length + "\r\n"),
                EMPTY_SNAPSHOT);
    }

    void propagate(List<String> command) {
        if (replicas.isEmpty()) {
            return;
        }
        byte[] encoded = Resp.bulkArray(command);
        replicas.forEach(replica -> replica.send(encoded));
        offset += encoded.length;
    }

    void forget(Client client) {
        replicas.remove(client);
    }

    /** WAIT numreplicas timeout: how many replicas have everything we've sent so far? */
    private byte[] waitForReplicas(Client client, List<String> args) {
        int wanted = Integer.parseInt(args.get(1));
        long timeoutMillis = Long.parseLong(args.get(2));

        // Nothing's been written yet, so every replica is trivially up to date.
        if (offset == 0 || replicas.isEmpty()) {
            return Resp.integer(replicas.size());
        }

        long target = offset;
        for (Client replica : replicas) {
            replica.send(GET_ACK);
        }
        offset += GET_ACK.length;

        long deadline = timeoutMillis == 0 ? Long.MAX_VALUE : System.currentTimeMillis() + timeoutMillis;
        try {
            while (caughtUp(target) < wanted) {
                long remaining = deadline - System.currentTimeMillis();
                if (remaining <= 0) {
                    break;
                }
                db.wait(deadline == Long.MAX_VALUE ? 0 : remaining);
            }
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        }
        return Resp.integer(caughtUp(target));
    }

    private int caughtUp(long target) {
        return (int) replicas.stream().filter(replica -> replica.acknowledgedOffset >= target).count();
    }

    static boolean isGetAck(List<String> command) {
        return command.size() >= 2
                && command.get(0).equalsIgnoreCase("REPLCONF")
                && command.get(1).toUpperCase(Locale.ROOT).equals("GETACK");
    }
}
