import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.InvalidPathException;
import java.nio.file.NoSuchFileException;
import java.nio.file.Path;
import java.util.Locale;

/**
 * The endpoints:
 *   GET  /                  200, empty
 *   GET  /echo/{text}       the text back, as text/plain
 *   GET  /user-agent        the User-Agent header back
 *   GET  /files/{name}      a file from the --directory
 *   POST /files/{name}      saves the body as a file in the --directory
 * HEAD works wherever GET does.
 */
final class Routes {
    private final Path directory; // null when --directory wasn't given

    Routes(Path directory) {
        this.directory = directory == null ? null : directory.toAbsolutePath().normalize();
    }

    Response handle(Request request) throws IOException {
        String path = request.path();
        String method = request.method().equals("HEAD") ? "GET" : request.method();

        if (path.equals("/")) {
            return method.equals("GET") ? new Response(200) : notAllowed("GET, HEAD");
        }
        if (path.startsWith("/echo/")) {
            return method.equals("GET") ? Response.text(path.substring("/echo/".length())) : notAllowed("GET, HEAD");
        }
        if (path.equals("/user-agent")) {
            if (!method.equals("GET")) {
                return notAllowed("GET, HEAD");
            }
            String userAgent = request.header("User-Agent");
            return Response.text(userAgent == null ? "" : userAgent);
        }
        if (path.startsWith("/files/") && directory != null) {
            return switch (method) {
                case "GET" -> readFile(path.substring("/files/".length()));
                case "POST" -> writeFile(path.substring("/files/".length()), request.body());
                default -> notAllowed("GET, HEAD, POST");
            };
        }
        return new Response(404);
    }

    private Response readFile(String name) throws IOException {
        Path file = resolve(name);
        if (file == null || !Files.isRegularFile(file)) {
            return new Response(404);
        }
        try {
            return new Response(200).body("application/octet-stream", Files.readAllBytes(file));
        } catch (NoSuchFileException deletedJustNow) {
            return new Response(404);
        }
    }

    private Response writeFile(String name, byte[] content) throws IOException {
        Path file = resolve(name);
        if (file == null || Files.isDirectory(file)) {
            return new Response(403);
        }
        Files.createDirectories(file.getParent());
        Files.write(file, content);
        return new Response(201);
    }

    /**
     * Maps a name from the URL to a file in the directory. Returns null for
     * names that would escape it, like "../../etc/passwd".
     */
    private Path resolve(String name) {
        String decoded = percentDecode(name);
        if (decoded == null || decoded.isEmpty() || decoded.indexOf('\0') >= 0) {
            return null;
        }
        Path file;
        try {
            file = directory.resolve(decoded).normalize();
        } catch (InvalidPathException e) {
            return null;
        }
        return file.startsWith(directory) && !file.equals(directory) ? file : null;
    }

    /**
     * Turns %2F and friends back into characters. Returns null if an escape is broken.
     * text holds one char per request byte, so even a name with no escapes goes through
     * the UTF-8 decode below, or a raw "é" would become "Ã©".
     */
    private static String percentDecode(String text) {
        byte[] out = new byte[text.length()];
        int length = 0;
        for (int i = 0; i < text.length(); i++) {
            char c = text.charAt(i);
            if (c == '%') {
                if (i + 2 >= text.length()) {
                    return null;
                }
                int high = Character.digit(text.charAt(i + 1), 16);
                int low = Character.digit(text.charAt(i + 2), 16);
                if (high < 0 || low < 0) {
                    return null;
                }
                out[length++] = (byte) (high << 4 | low);
                i += 2;
            } else {
                out[length++] = (byte) c;
            }
        }
        return new String(out, 0, length, StandardCharsets.UTF_8);
    }

    private static Response notAllowed(String allowed) {
        return new Response(405).header("Allow", allowed);
    }

    /**
     * Picks gzip if the client's Accept-Encoding lists it, like "deflate, gzip;q=0.8".
     * A q of 0 means "not this one".
     */
    static boolean acceptsGzip(Request request) {
        String accepted = request.header("Accept-Encoding");
        if (accepted == null) {
            return false;
        }
        for (String entry : accepted.split(",")) {
            // A limit of -1 keeps empty pieces, so an entry like ";" gives ["", ""] rather than an empty array.
            String[] parts = entry.split(";", -1);
            if (!parts[0].strip().toLowerCase(Locale.ROOT).equals("gzip")) {
                continue;
            }
            for (int i = 1; i < parts.length; i++) {
                String parameter = parts[i].strip().toLowerCase(Locale.ROOT);
                if (parameter.startsWith("q=")) {
                    try {
                        return Double.parseDouble(parameter.substring(2)) > 0;
                    } catch (NumberFormatException e) {
                        return false;
                    }
                }
            }
            return true;
        }
        return false;
    }
}
