import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;

/**
 * The keyspace. Like real Redis, only one command runs at a time: callers hold
 * this object's monitor. Blocking commands wait() on it, and every change
 * calls notifyAll() so that they can check again.
 */
final class Database {
    private final Map<String, Object> values = new HashMap<>();
    private final Map<String, Long> expiresAt = new HashMap<>();

    // Bumped on every change to a key. WATCH remembers these, and EXEC compares.
    private final Map<String, Long> versions = new HashMap<>();

    /** The value, or null if the key is missing or has expired. */
    Object get(String key) {
        Long deadline = expiresAt.get(key);
        if (deadline != null && deadline <= System.currentTimeMillis()) {
            values.remove(key);
            expiresAt.remove(key);
        }
        return values.get(key);
    }

    /** Same as get(key), but complains if the key holds some other kind of value. */
    <T> T get(String key, Class<T> type) {
        Object value = get(key);
        if (value != null && !type.isInstance(value)) {
            throw CommandError.wrongType();
        }
        return type.cast(value);
    }

    /** Stores a value and leaves any expiry alone. SET clears it separately. */
    void put(String key, Object value) {
        values.put(key, value);
        touch(key);
    }

    void expireAt(String key, Long deadline) {
        if (deadline == null) {
            expiresAt.remove(key);
        } else {
            expiresAt.put(key, deadline);
        }
    }

    boolean remove(String key) {
        boolean existed = get(key) != null;
        values.remove(key);
        expiresAt.remove(key);
        if (existed) {
            touch(key);
        }
        return existed;
    }

    /** Call after changing a value in place, like pushing onto a list. */
    void touch(String key) {
        versions.merge(key, 1L, Long::sum);
        notifyAll();
    }

    long version(String key) {
        return versions.getOrDefault(key, 0L);
    }

    List<String> keys() {
        List<String> live = new ArrayList<>();
        for (String key : new ArrayList<>(values.keySet())) {
            if (get(key) != null) {
                live.add(key);
            }
        }
        return live;
    }

    String typeOf(String key) {
        Object value = get(key);
        if (value == null) {
            return "none";
        }
        if (value instanceof String) {
            return "string";
        }
        if (value instanceof List) {
            return "list";
        }
        if (value instanceof SortedSet) {
            return "zset";
        }
        return value instanceof StreamCommands.Stream ? "stream" : "unknown";
    }
}
