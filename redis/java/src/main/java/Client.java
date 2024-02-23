import java.io.IOException;
import java.io.OutputStream;
import java.util.HashMap;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;

/** Everything we track about one connection. */
final class Client {
    private final OutputStream out;

    boolean authenticated;
    String username = "default";

    /** Commands waiting for EXEC. Null when we're not inside MULTI. */
    List<List<String>> queuedCommands;

    /** Set when something sent during MULTI couldn't be queued, which dooms the EXEC. */
    boolean transactionRejected;

    /** Key to the version it had when WATCH was called. */
    final Map<String, Long> watchedVersions = new HashMap<>();

    final Set<String> channels = new LinkedHashSet<>();

    /** For a replica connected to us: how far into our stream it says it has got. */
    long acknowledgedOffset;

    /** out can be null for internal work like replaying the AOF, where nobody's listening. */
    Client(OutputStream out, boolean authenticated) {
        this.out = out;
        this.authenticated = authenticated;
    }

    boolean inTransaction() {
        return queuedCommands != null;
    }

    boolean isSubscribed() {
        return !channels.isEmpty();
    }

    /**
     * Synchronized because other connections write here too, when they PUBLISH
     * to a channel we're in or when we're a replica receiving their writes.
     */
    synchronized void send(byte[] bytes) {
        if (out == null) {
            return;
        }
        try {
            out.write(bytes);
            out.flush();
        } catch (IOException e) {
            // The reading side will notice the broken connection and clean up.
        }
    }
}
