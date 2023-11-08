import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.OutputStream;
import java.nio.charset.StandardCharsets;
import java.util.LinkedHashMap;
import java.util.Map;
import java.util.zip.GZIPOutputStream;

/** An HTTP response, built up and then written out in one go. */
final class Response {
    private static final Map<Integer, String> REASONS = Map.ofEntries(
            Map.entry(200, "OK"),
            Map.entry(201, "Created"),
            Map.entry(400, "Bad Request"),
            Map.entry(403, "Forbidden"),
            Map.entry(404, "Not Found"),
            Map.entry(405, "Method Not Allowed"),
            Map.entry(413, "Content Too Large"),
            Map.entry(431, "Request Header Fields Too Large"),
            Map.entry(500, "Internal Server Error"),
            Map.entry(501, "Not Implemented"),
            Map.entry(505, "HTTP Version Not Supported"));

    final int status;
    private final Map<String, String> headers = new LinkedHashMap<>();
    private byte[] body = new byte[0];

    Response(int status) {
        this.status = status;
    }

    /**
     * text comes from the request, which is read as ISO-8859-1 (one char per byte), so
     * encoding it the same way sends back exactly the bytes the client sent. UTF-8 here
     * would turn each non-ASCII byte into two.
     */
    static Response text(String text) {
        return new Response(200).body("text/plain", text.getBytes(StandardCharsets.ISO_8859_1));
    }

    Response header(String name, String value) {
        headers.put(name, value);
        return this;
    }

    Response body(String contentType, byte[] content) {
        headers.put("Content-Type", contentType);
        this.body = content;
        return this;
    }

    /** Compresses the body with gzip. Content-Length, added when writing, then gives the compressed size. */
    Response gzip() throws IOException {
        ByteArrayOutputStream compressed = new ByteArrayOutputStream();
        try (GZIPOutputStream gzip = new GZIPOutputStream(compressed)) {
            gzip.write(body);
        }
        body = compressed.toByteArray();
        headers.put("Content-Encoding", "gzip");
        return this;
    }

    boolean hasBody() {
        return body.length > 0;
    }

    /** A response to HEAD gets the same headers as GET would, but no body. */
    void writeTo(OutputStream out, boolean includeBody) throws IOException {
        StringBuilder head = new StringBuilder();
        head.append("HTTP/1.1 ").append(status).append(' ').append(REASONS.getOrDefault(status, "Unknown")).append("\r\n");
        for (Map.Entry<String, String> header : headers.entrySet()) {
            head.append(header.getKey()).append(": ").append(header.getValue()).append("\r\n");
        }
        // Content-Length is always sent, even when it's 0. Without it, a client on a
        // kept-alive connection can't tell where this response ends and the next begins.
        head.append("Content-Length: ").append(body.length).append("\r\n");
        head.append("\r\n");
        out.write(head.toString().getBytes(StandardCharsets.ISO_8859_1));
        if (includeBody) {
            out.write(body);
        }
        out.flush();
    }
}
