import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.HexFormat;
import java.util.List;
import java.util.Locale;
import java.util.Map;

/** Users, their passwords, and AUTH. */
final class Acl {
    private static final class User {
        // volatile because new connections read it without taking the database lock
        volatile boolean noPassword;
        final List<String> passwordHashes = new ArrayList<>();
    }

    private final Map<String, User> users = new HashMap<>();

    Acl() {
        // Out of the box the default user needs no password, so everyone gets in.
        User defaultUser = new User();
        defaultUser.noPassword = true;
        users.put("default", defaultUser);
    }

    /** Whether a brand new connection starts out logged in. */
    boolean passwordlessLogin() {
        return users.get("default").noPassword;
    }

    void register(Map<String, Commands.Handler> handlers) {
        handlers.put("ACL", this::acl);
        handlers.put("AUTH", this::auth);
    }

    private byte[] acl(Client client, List<String> args) {
        return switch (args.get(1).toUpperCase(Locale.ROOT)) {
            case "WHOAMI" -> Resp.bulk(client.username);
            case "GETUSER" -> describe(args.get(2));
            case "SETUSER" -> {
                User user = users.computeIfAbsent(args.get(2), name -> new User());
                args.subList(3, args.size()).forEach(rule -> apply(user, rule));
                yield Resp.OK;
            }
            default -> throw new CommandError("ERR unknown subcommand '" + args.get(1) + "'");
        };
    }

    private byte[] describe(String name) {
        User user = users.get(name);
        if (user == null) {
            return Resp.NULL_BULK;
        }
        return Resp.array(List.of(
                Resp.bulk("flags"), Resp.bulkArray(user.noPassword ? List.of("nopass") : List.of()),
                Resp.bulk("passwords"), Resp.bulkArray(user.passwordHashes)));
    }

    private static void apply(User user, String rule) {
        if (rule.startsWith(">")) {
            user.passwordHashes.add(sha256(rule.substring(1)));
            user.noPassword = false;
        } else if (rule.startsWith("<")) {
            user.passwordHashes.remove(sha256(rule.substring(1)));
        } else if (rule.equalsIgnoreCase("nopass")) {
            user.noPassword = true;
            user.passwordHashes.clear();
        } else if (rule.equalsIgnoreCase("resetpass")) {
            user.noPassword = false;
            user.passwordHashes.clear();
        } else if (!rule.equalsIgnoreCase("on") && !rule.equalsIgnoreCase("off")) {
            throw new CommandError("ERR Error in ACL SETUSER modifier '" + rule + "': Syntax error");
        }
    }

    /** AUTH password, or AUTH username password. */
    private byte[] auth(Client client, List<String> args) {
        if (args.size() < 2) {
            throw new IndexOutOfBoundsException();
        }
        String name = args.size() > 2 ? args.get(1) : "default";
        String password = args.get(args.size() - 1);

        User user = users.get(name);
        if (user == null || !(user.noPassword || user.passwordHashes.contains(sha256(password)))) {
            return Resp.error("WRONGPASS invalid username-password pair or user is disabled.");
        }
        client.authenticated = true;
        client.username = name;
        return Resp.OK;
    }

    // Like Redis, we only ever keep the hash of a password, never the password itself.
    private static String sha256(String text) {
        try {
            return HexFormat.of().formatHex(MessageDigest.getInstance("SHA-256").digest(Resp.bytes(text)));
        } catch (NoSuchAlgorithmException e) {
            throw new IllegalStateException("every JVM has SHA-256", e);
        }
    }
}
