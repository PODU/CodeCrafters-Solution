import java.io.BufferedInputStream;
import java.io.EOFException;
import java.io.IOException;
import java.io.InputStream;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;

/** Reads commands off a connection, keeping count of the bytes for replication offsets. */
final class RespReader {
    private final InputStream in;
    private long bytesRead;

    RespReader(InputStream in) {
        this.in = new BufferedInputStream(in);
    }

    long bytesRead() {
        return bytesRead;
    }

    /** The next command as a list of arguments, or null once the other side hangs up. */
    List<String> readCommand() throws IOException {
        int first = read();
        if (first == -1) {
            return null;
        }
        if (first != '*') {
            // An "inline" command, which is what you get from typing into telnet or nc.
            String line = (char) first + readLine();
            return Arrays.stream(line.trim().split("\\s+")).filter(word -> !word.isEmpty()).toList();
        }

        int count = Integer.parseInt(readLine());
        List<String> args = new ArrayList<>(count);
        for (int i = 0; i < count; i++) {
            expect('$');
            int length = Integer.parseInt(readLine());
            args.add(Resp.string(readExactly(length)));
            readExactly(2);
        }
        return args;
    }

    /** One line, without its line ending. */
    String readLine() throws IOException {
        StringBuilder line = new StringBuilder();
        int b;
        while ((b = read()) != '\n') {
            if (b == -1) {
                throw new EOFException("connection closed mid-line");
            }
            line.append((char) b);
        }
        int end = line.length();
        if (end > 0 && line.charAt(end - 1) == '\r') {
            line.setLength(end - 1);
        }
        return line.toString();
    }

    /** The snapshot a master sends after FULLRESYNC: like a bulk string, minus the trailing \r\n. */
    byte[] readSnapshot() throws IOException {
        expect('$');
        return readExactly(Integer.parseInt(readLine()));
    }

    private int read() throws IOException {
        int b = in.read();
        if (b >= 0) {
            bytesRead++;
        }
        return b;
    }

    private byte[] readExactly(int length) throws IOException {
        byte[] data = in.readNBytes(length);
        if (data.length < length) {
            throw new EOFException("connection closed mid-value");
        }
        bytesRead += length;
        return data;
    }

    private void expect(char expected) throws IOException {
        int b = read();
        if (b != expected) {
            throw new IOException("protocol error: expected '" + expected + "' but got " + b);
        }
    }
}
