import java.net.URLDecoder;
import java.nio.charset.StandardCharsets;
import java.util.HexFormat;

/** A magnet link: magnet:?xt=urn:btih:<hex info hash>&dn=<name>&tr=<tracker url> */
record Magnet(byte[] infoHash, String name, String trackerUrl) {
    private static final String HASH_PREFIX = "urn:btih:";

    static Magnet parse(String link) {
        if (!link.startsWith("magnet:?")) {
            throw new IllegalArgumentException("not a magnet link: " + link);
        }
        byte[] infoHash = null;
        String name = null;
        String tracker = null;
        for (String parameter : link.substring("magnet:?".length()).split("&")) {
            int equals = parameter.indexOf('=');
            if (equals < 0) {
                continue;
            }
            String key = parameter.substring(0, equals);
            String value = URLDecoder.decode(parameter.substring(equals + 1), StandardCharsets.UTF_8);
            switch (key) {
                case "xt" -> {
                    if (value.startsWith(HASH_PREFIX)) {
                        infoHash = HexFormat.of().parseHex(value.substring(HASH_PREFIX.length()));
                    }
                }
                case "dn" -> name = value;
                case "tr" -> tracker = tracker == null ? value : tracker; // we only use the first tracker
                default -> { }
            }
        }
        if (infoHash == null) {
            throw new IllegalArgumentException("magnet link has no xt=urn:btih: info hash");
        }
        return new Magnet(infoHash, name, tracker);
    }
}
