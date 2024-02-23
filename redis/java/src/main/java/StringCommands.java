import java.util.ArrayList;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.regex.Pattern;

/** Plain string keys, plus the commands that work on any key. */
final class StringCommands {
    private final Database db;

    StringCommands(Database db) {
        this.db = db;
    }

    void register(Map<String, Commands.Handler> handlers) {
        handlers.put("SET", this::set);
        handlers.put("GET", (client, args) -> Resp.bulk(db.get(args.get(1), String.class)));
        handlers.put("DEL", this::del);
        handlers.put("INCR", this::incr);
        handlers.put("TYPE", (client, args) -> Resp.simple(db.typeOf(args.get(1))));
        handlers.put("KEYS", this::keys);
    }

    private byte[] set(Client client, List<String> args) {
        String key = args.get(1);
        Long deadline = null;
        for (int i = 3; i < args.size(); i++) {
            switch (args.get(i).toUpperCase(Locale.ROOT)) {
                case "EX" -> deadline = System.currentTimeMillis() + Long.parseLong(args.get(++i)) * 1000;
                case "PX" -> deadline = System.currentTimeMillis() + Long.parseLong(args.get(++i));
                default -> throw new CommandError("ERR syntax error");
            }
        }
        db.put(key, args.get(2));
        db.expireAt(key, deadline);
        return Resp.OK;
    }

    private byte[] del(Client client, List<String> args) {
        if (args.size() < 2) {
            throw new IndexOutOfBoundsException();
        }
        return Resp.integer(args.subList(1, args.size()).stream().filter(db::remove).count());
    }

    private byte[] incr(Client client, List<String> args) {
        String key = args.get(1);
        String current = db.get(key, String.class);
        long value;
        try {
            value = Math.addExact(current == null ? 0 : Long.parseLong(current), 1);
        } catch (NumberFormatException | ArithmeticException e) {
            throw new CommandError("ERR value is not an integer or out of range");
        }
        db.put(key, Long.toString(value));
        return Resp.integer(value);
    }

    private byte[] keys(Client client, List<String> args) {
        Pattern pattern = globToRegex(args.get(1));
        List<String> matches = new ArrayList<>();
        for (String key : db.keys()) {
            if (pattern.matcher(key).matches()) {
                matches.add(key);
            }
        }
        return Resp.bulkArray(matches);
    }

    /** Redis patterns: * for anything, ? for one char, [abc] for a set, \ to escape. */
    private static Pattern globToRegex(String glob) {
        StringBuilder regex = new StringBuilder();
        for (int i = 0; i < glob.length(); i++) {
            char c = glob.charAt(i);
            switch (c) {
                case '*' -> regex.append(".*");
                case '?' -> regex.append('.');
                case '[' -> {
                    int close = glob.indexOf(']', i + 1);
                    if (close < 0) {
                        regex.append("\\[");
                    } else {
                        String set = glob.substring(i + 1, close).replace("\\", "\\\\");
                        regex.append('[').append(set.startsWith("^") ? "\\" + set : set).append(']');
                        i = close;
                    }
                }
                case '\\' -> {
                    if (i + 1 < glob.length()) {
                        regex.append(Pattern.quote(String.valueOf(glob.charAt(++i))));
                    }
                }
                default -> regex.append(Pattern.quote(String.valueOf(c)));
            }
        }
        return Pattern.compile(regex.toString(), Pattern.DOTALL);
    }
}
