import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.function.Consumer;

final class ListCommands {
    private final Database db;
    private final Consumer<List<String>> writeLog;

    // Clients blocked in BLPOP, per key, in the order they started waiting.
    // Whoever has waited longest gets the next element.
    private final Map<String, ArrayDeque<Object>> waiting = new HashMap<>();

    ListCommands(Database db, Consumer<List<String>> writeLog) {
        this.db = db;
        this.writeLog = writeLog;
    }

    void register(Map<String, Commands.Handler> handlers) {
        handlers.put("RPUSH", (client, args) -> push(args, false));
        handlers.put("LPUSH", (client, args) -> push(args, true));
        handlers.put("LRANGE", this::range);
        handlers.put("LLEN", (client, args) -> {
            List<String> list = list(args.get(1));
            return Resp.integer(list == null ? 0 : list.size());
        });
        handlers.put("LPOP", this::pop);
        handlers.put("BLPOP", this::blockingPop);
    }

    private byte[] push(List<String> args, boolean atFront) {
        String key = args.get(1);
        List<String> values = args.subList(2, args.size());
        if (values.isEmpty()) {
            throw new IndexOutOfBoundsException();
        }

        List<String> list = list(key);
        if (list == null) {
            list = new ArrayList<>();
            db.put(key, list);
        }
        for (String value : values) {
            if (atFront) {
                list.add(0, value); // so LPUSH a b c gives c b a, like Redis
            } else {
                list.add(value);
            }
        }
        db.touch(key);
        return Resp.integer(list.size());
    }

    private byte[] range(Client client, List<String> args) {
        List<String> list = list(args.get(1));
        if (list == null) {
            return Resp.EMPTY_ARRAY;
        }
        int[] bounds = resolveRange(Long.parseLong(args.get(2)), Long.parseLong(args.get(3)), list.size());
        return bounds == null ? Resp.EMPTY_ARRAY : Resp.bulkArray(list.subList(bounds[0], bounds[1] + 1));
    }

    private byte[] pop(Client client, List<String> args) {
        String key = args.get(1);
        List<String> list = list(key);
        if (args.size() < 3) {
            return Resp.bulk(list == null ? null : removeFirst(key, list, 1).get(0));
        }

        int count = Integer.parseInt(args.get(2));
        if (count < 0) {
            throw new CommandError("ERR value is out of range, must be positive");
        }
        return list == null ? Resp.NULL_ARRAY : Resp.bulkArray(removeFirst(key, list, count));
    }

    private byte[] blockingPop(Client client, List<String> args) {
        List<String> keys = args.subList(1, args.size() - 1);
        if (keys.isEmpty()) {
            throw new IndexOutOfBoundsException();
        }
        double seconds;
        try {
            seconds = Double.parseDouble(args.get(args.size() - 1));
        } catch (NumberFormatException e) {
            throw new CommandError("ERR timeout is not a float or out of range");
        }
        if (seconds < 0) {
            throw new CommandError("ERR timeout is negative");
        }

        Object ticket = new Object();
        keys.forEach(key -> waiting.computeIfAbsent(key, k -> new ArrayDeque<>()).addLast(ticket));
        long deadline = seconds == 0 ? Long.MAX_VALUE : System.currentTimeMillis() + (long) Math.ceil(seconds * 1000);
        try {
            while (true) {
                for (String key : keys) {
                    List<String> list = list(key);
                    if (list != null && waiting.get(key).peekFirst() == ticket) {
                        String value = removeFirst(key, list, 1).get(0);
                        // Replicas and the AOF need a plain pop. Replaying a BLPOP could block them.
                        writeLog.accept(List.of("LPOP", key));
                        return Resp.bulkArray(List.of(key, value));
                    }
                }
                long remaining = deadline - System.currentTimeMillis();
                if (remaining <= 0) {
                    return Resp.NULL_ARRAY;
                }
                db.wait(deadline == Long.MAX_VALUE ? 0 : remaining);
            }
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
            return Resp.NULL_ARRAY;
        } finally {
            for (String key : keys) {
                ArrayDeque<Object> queue = waiting.get(key);
                queue.remove(ticket);
                if (queue.isEmpty()) {
                    waiting.remove(key);
                }
            }
            db.notifyAll(); // the next client in line may be able to go now
        }
    }

    private List<String> removeFirst(String key, List<String> list, int count) {
        List<String> taken = new ArrayList<>(list.subList(0, Math.min(count, list.size())));
        list.subList(0, taken.size()).clear();
        if (list.isEmpty()) {
            db.remove(key); // Redis never keeps an empty list around
        } else {
            db.touch(key);
        }
        return taken;
    }

    @SuppressWarnings("unchecked")
    private List<String> list(String key) {
        return db.get(key, List.class);
    }

    /**
     * Turns Redis-style inclusive start and stop indexes, where negative values
     * count back from the end, into real ones. Null means the range is empty.
     */
    static int[] resolveRange(long start, long stop, int length) {
        if (start < 0) {
            start = Math.max(0, length + start);
        }
        if (stop < 0) {
            stop = length + stop;
        }
        stop = Math.min(stop, length - 1);
        if (start >= length || start > stop) {
            return null;
        }
        return new int[] {(int) start, (int) stop};
    }
}
