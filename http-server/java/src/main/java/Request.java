import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;
import java.util.LinkedHashMap;
import java.util.Locale;
import java.util.Map;

/** One parsed HTTP/1.x request. Header names are stored in lower case, since they're case-insensitive. */
record Request(String method, String target, String version, Map<String, String> headers, byte[] body) {

    /** The request was malformed. status is the error to answer with, usually 400. */
    static final class BadRequest extends Exception {
        private static final long serialVersionUID = 1L;
        final int status;

        BadRequest(int status, String message) {
            super(message);
            this.status = status;
        }
    }

    private static final int MAX_LINE = 8 * 1024;
    private static final int MAX_HEADERS = 100;
    static final int MAX_BODY = 16 * 1024 * 1024;

    String header(String name) {
        return headers.get(name.toLowerCase(Locale.ROOT));
    }

    /** The path part of the target, without any "?query". */
    String path() {
        int question = target.indexOf('?');
        return question < 0 ? target : target.substring(0, question);
    }

    /**
     * Should the connection stay open after this request? HTTP/1.1 keeps it
     * open unless told "close", and HTTP/1.0 closes it unless told "keep-alive".
     */
    boolean keepAlive() {
        String conn = header("Connection");
        String tokens = conn == null ? "" : conn.toLowerCase(Locale.ROOT);
        if (version.equals("HTTP/1.0")) {
            return tokens.contains("keep-alive");
        }
        return !tokens.contains("close");
    }

    /** Reads the next request, or returns null if the client closed the connection cleanly between requests. */
    static Request read(InputStream in) throws IOException, BadRequest {
        String requestLine = readLine(in);
        // Some clients send stray blank lines between requests, and RFC 9112 says to skip them.
        while (requestLine != null && requestLine.isEmpty()) {
            requestLine = readLine(in);
        }
        if (requestLine == null) {
            return null;
        }

        String[] parts = requestLine.split(" ");
        if (parts.length != 3 || parts[0].isEmpty() || parts[1].isEmpty()) {
            throw new BadRequest(400, "bad request line: " + requestLine);
        }
        String version = parts[2];
        if (!version.equals("HTTP/1.1") && !version.equals("HTTP/1.0")) {
            throw new BadRequest(505, "unsupported version " + version);
        }

        Map<String, String> headers = new LinkedHashMap<>();
        while (true) {
            String line = readLine(in);
            if (line == null) {
                throw new BadRequest(400, "connection closed in the middle of the headers");
            }
            if (line.isEmpty()) {
                break; // a blank line ends the headers
            }
            if (headers.size() >= MAX_HEADERS) {
                throw new BadRequest(431, "too many headers");
            }
            int colon = line.indexOf(':');
            if (colon <= 0) {
                throw new BadRequest(400, "bad header line: " + line);
            }
            String name = line.substring(0, colon).strip().toLowerCase(Locale.ROOT);
            String value = line.substring(colon + 1).strip();
            // A repeated header is the same as one header with the values joined by commas.
            headers.merge(name, value, (first, second) -> first + ", " + second);
        }

        return new Request(parts[0], parts[1], version, headers, readBody(in, headers));
    }

    private static byte[] readBody(InputStream in, Map<String, String> headers) throws IOException, BadRequest {
        String transferEncoding = headers.get("transfer-encoding");
        if (transferEncoding != null) {
            if (!transferEncoding.equalsIgnoreCase("chunked")) {
                throw new BadRequest(501, "unsupported transfer encoding " + transferEncoding);
            }
            return readChunked(in);
        }

        String contentLength = headers.get("content-length");
        if (contentLength == null) {
            return new byte[0];
        }
        long length;
        try {
            length = Long.parseLong(contentLength);
        } catch (NumberFormatException e) {
            throw new BadRequest(400, "bad Content-Length: " + contentLength);
        }
        if (length < 0) {
            throw new BadRequest(400, "bad Content-Length: " + contentLength);
        }
        if (length > MAX_BODY) {
            throw new BadRequest(413, "body too big");
        }
        byte[] body = in.readNBytes((int) length);
        if (body.length < length) {
            throw new BadRequest(400, "connection closed before the whole body arrived");
        }
        return body;
    }

    /** Chunked bodies are a series of "<size in hex>\r\n<data>\r\n", ending with a chunk of size 0. */
    private static byte[] readChunked(InputStream in) throws IOException, BadRequest {
        ByteArrayOutputStream body = new ByteArrayOutputStream();
        while (true) {
            String sizeLine = readLine(in);
            if (sizeLine == null) {
                throw new BadRequest(400, "connection closed in the middle of a chunked body");
            }
            int semicolon = sizeLine.indexOf(';'); // chunk extensions can follow the size; they're ignored
            String hex = (semicolon < 0 ? sizeLine : sizeLine.substring(0, semicolon)).strip();
            int size;
            try {
                size = Integer.parseInt(hex, 16);
            } catch (NumberFormatException e) {
                throw new BadRequest(400, "bad chunk size: " + sizeLine);
            }
            if (size < 0 || body.size() + (long) size > MAX_BODY) {
                throw new BadRequest(413, "body too big");
            }
            if (size == 0) {
                // Optional trailer headers follow the last chunk, up to a blank line.
                String trailer;
                do {
                    trailer = readLine(in);
                } while (trailer != null && !trailer.isEmpty());
                return body.toByteArray();
            }
            byte[] chunk = in.readNBytes(size);
            if (chunk.length < size) {
                throw new BadRequest(400, "connection closed in the middle of a chunk");
            }
            body.writeBytes(chunk);
            readLine(in); // the CRLF after each chunk's data
        }
    }

    /**
     * Reads one line, without its line ending. Lines should end in CRLF, but a bare
     * LF is accepted too. Returns null at the end of the stream if nothing was read.
     */
    private static String readLine(InputStream in) throws IOException, BadRequest {
        ByteArrayOutputStream line = new ByteArrayOutputStream();
        while (true) {
            int b = in.read();
            if (b < 0) {
                if (line.size() == 0) {
                    return null;
                }
                throw new BadRequest(400, "connection closed in the middle of a line");
            }
            if (b == '\n') {
                break;
            }
            line.write(b);
            if (line.size() > MAX_LINE) {
                throw new BadRequest(431, "line too long");
            }
        }
        byte[] bytes = line.toByteArray();
        int length = bytes.length > 0 && bytes[bytes.length - 1] == '\r' ? bytes.length - 1 : bytes.length;
        return new String(bytes, 0, length, StandardCharsets.ISO_8859_1);
    }
}
