import java.util.ArrayList;
import java.util.List;
import java.util.Locale;
import java.util.Map;

final class StreamCommands {

    record Id(long millis, long sequence) implements Comparable<Id> {
        static final Id ZERO = new Id(0, 0);
        static final Id MAX = new Id(Long.MAX_VALUE, Long.MAX_VALUE);

        @Override
        public int compareTo(Id other) {
            int byTime = Long.compare(millis, other.millis);
            return byTime != 0 ? byTime : Long.compare(sequence, other.sequence);
        }

        @Override
        public String toString() {
            return millis + "-" + sequence;
        }
    }

    record Entry(Id id, List<String> fields) { }

    static final class Stream {
        final List<Entry> entries = new ArrayList<>();
        Id lastId = Id.ZERO;
    }

    private final Database db;

    StreamCommands(Database db) {
        this.db = db;
    }

    void register(Map<String, Commands.Handler> handlers) {
        handlers.put("XADD", this::add);
        handlers.put("XRANGE", this::range);
        handlers.put("XREAD", this::read);
    }

    private byte[] add(Client client, List<String> args) {
        String key = args.get(1);
        List<String> fields = new ArrayList<>(args.subList(3, args.size()));
        if (fields.isEmpty() || fields.size() % 2 != 0) {
            throw new IndexOutOfBoundsException();
        }

        Stream stream = db.get(key, Stream.class);
        // Work the ID out before creating anything, so a rejected XADD leaves no empty stream behind.
        Id id = nextId(args.get(2), stream == null ? Id.ZERO : stream.lastId);
        if (stream == null) {
            stream = new Stream();
            db.put(key, stream);
        }
        stream.entries.add(new Entry(id, fields));
        stream.lastId = id;
        db.touch(key);
        return Resp.bulk(id.toString());
    }

    /** Handles the three ways to give an ID: 5-3, 5-* and *. */
    private static Id nextId(String requested, Id last) {
        Id id;
        if (requested.equals("*")) {
            long millis = Math.max(System.currentTimeMillis(), last.millis);
            id = new Id(millis, millis == last.millis ? last.sequence + 1 : 0);
        } else {
            int dash = requested.indexOf('-');
            long millis = parsePart(dash < 0 ? requested : requested.substring(0, dash));
            String sequence = dash < 0 ? "0" : requested.substring(dash + 1);
            if (sequence.equals("*")) {
                // Time 0 starts at sequence 1, because 0-0 isn't a valid ID.
                long next = millis == last.millis ? last.sequence + 1 : (millis == 0 ? 1 : 0);
                id = new Id(millis, next);
            } else {
                id = new Id(millis, parsePart(sequence));
            }
        }

        if (id.compareTo(Id.ZERO) == 0) {
            throw new CommandError("ERR The ID specified in XADD must be greater than 0-0");
        }
        if (id.compareTo(last) <= 0) {
            throw new CommandError("ERR The ID specified in XADD is equal or smaller than the target stream top item");
        }
        return id;
    }

    private byte[] range(Client client, List<String> args) {
        Stream stream = db.get(args.get(1), Stream.class);
        Id start = parseBound(args.get(2), false);
        Id end = parseBound(args.get(3), true);
        if (stream == null) {
            return Resp.EMPTY_ARRAY;
        }

        List<byte[]> matches = new ArrayList<>();
        for (Entry entry : stream.entries) {
            if (entry.id.compareTo(start) >= 0 && entry.id.compareTo(end) <= 0) {
                matches.add(encode(entry));
            }
        }
        return Resp.array(matches);
    }

    /** XREAD [BLOCK ms] STREAMS key1 key2 ... id1 id2 ... */
    private byte[] read(Client client, List<String> args) {
        Long blockMillis = null;
        int streamsAt = -1;
        for (int i = 1; i < args.size() && streamsAt < 0; i++) {
            switch (args.get(i).toUpperCase(Locale.ROOT)) {
                case "BLOCK" -> blockMillis = Long.parseLong(args.get(++i));
                case "COUNT" -> i++; // accepted, but we always return everything
                case "STREAMS" -> streamsAt = i;
                default -> throw new CommandError("ERR syntax error");
            }
        }
        int remaining = args.size() - streamsAt - 1;
        if (streamsAt < 0 || remaining == 0 || remaining % 2 != 0) {
            throw new CommandError("ERR Unbalanced 'xread' list of streams: for each stream key an ID must be specified.");
        }

        int count = remaining / 2;
        List<String> keys = args.subList(streamsAt + 1, streamsAt + 1 + count);
        List<Id> after = new ArrayList<>();
        for (int i = 0; i < count; i++) {
            String id = args.get(streamsAt + 1 + count + i);
            // $ means "only what arrives from now on", so pin it to today's last ID.
            if (id.equals("$")) {
                Stream stream = db.get(keys.get(i), Stream.class);
                after.add(stream == null ? Id.ZERO : stream.lastId);
            } else {
                after.add(parseBound(id, false));
            }
        }

        long deadline = blockMillis == null || blockMillis == 0 ? Long.MAX_VALUE : System.currentTimeMillis() + blockMillis;
        try {
            while (true) {
                List<byte[]> found = newEntries(keys, after);
                if (!found.isEmpty()) {
                    return Resp.array(found);
                }
                long wait = deadline - System.currentTimeMillis();
                if (blockMillis == null || wait <= 0) {
                    return Resp.NULL_ARRAY;
                }
                db.wait(deadline == Long.MAX_VALUE ? 0 : wait);
            }
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
            return Resp.NULL_ARRAY;
        }
    }

    private List<byte[]> newEntries(List<String> keys, List<Id> after) {
        List<byte[]> result = new ArrayList<>();
        for (int i = 0; i < keys.size(); i++) {
            Stream stream = db.get(keys.get(i), Stream.class);
            if (stream == null) {
                continue;
            }
            List<byte[]> entries = new ArrayList<>();
            for (Entry entry : stream.entries) {
                if (entry.id.compareTo(after.get(i)) > 0) {
                    entries.add(encode(entry));
                }
            }
            if (!entries.isEmpty()) {
                result.add(Resp.array(List.of(Resp.bulk(keys.get(i)), Resp.array(entries))));
            }
        }
        return result;
    }

    /** Range ends: - and + for the very start and end, and a bare time means all of its sequences. */
    private static Id parseBound(String text, boolean isEnd) {
        if (text.equals("-")) {
            return Id.ZERO;
        }
        if (text.equals("+")) {
            return Id.MAX;
        }
        int dash = text.indexOf('-');
        if (dash < 0) {
            return new Id(parsePart(text), isEnd ? Long.MAX_VALUE : 0);
        }
        return new Id(parsePart(text.substring(0, dash)), parsePart(text.substring(dash + 1)));
    }

    private static long parsePart(String text) {
        try {
            long value = Long.parseLong(text);
            if (value >= 0) {
                return value;
            }
        } catch (NumberFormatException e) {
            // falls through to the error below
        }
        throw new CommandError("ERR Invalid stream ID specified as stream command argument");
    }

    private static byte[] encode(Entry entry) {
        return Resp.array(List.of(Resp.bulk(entry.id.toString()), Resp.bulkArray(entry.fields)));
    }
}
