import java.io.Closeable;
import java.io.IOException;
import java.nio.ByteBuffer;
import java.nio.channels.FileChannel;
import java.nio.charset.Charset;
import java.nio.charset.StandardCharsets;
import java.nio.file.Path;
import java.nio.file.StandardOpenOption;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/** A SQLite database file, opened read-only. See https://www.sqlite.org/fileformat.html */
final class Database implements Closeable {
    /** A row of sqlite_schema: one table, index, view or trigger. */
    record SchemaEntry(String type, String name, String tableName, int rootPage, String sql) { }

    private static final byte[] MAGIC = "SQLite format 3\0".getBytes(StandardCharsets.US_ASCII);

    final int pageSize;
    /** The page size minus the bytes some extensions reserve at the end of each page. */
    final int usableSize;
    final Charset textEncoding;

    private final FileChannel file;
    // Lookups by rowid keep coming back to the same few interior pages, so keep
    // the most recently used pages around.
    private final Map<Integer, Page> cache = new LinkedHashMap<>(64, 0.75f, true) {
        @Override
        protected boolean removeEldestEntry(Map.Entry<Integer, Page> eldest) {
            return size() > 256;
        }
    };

    private Database(FileChannel file, byte[] header) throws IOException {
        this.file = file;
        for (int i = 0; i < MAGIC.length; i++) {
            if (header[i] != MAGIC[i]) {
                throw new IOException("file is not a database");
            }
        }
        int size = new Cursor(header, 16).u16();
        this.pageSize = size == 1 ? 65536 : size; // 65536 doesn't fit in two bytes, so it's stored as 1
        this.usableSize = pageSize - (header[20] & 0xFF);
        this.textEncoding = switch (new Cursor(header, 56).u32()) {
            case 2 -> StandardCharsets.UTF_16LE;
            case 3 -> StandardCharsets.UTF_16BE;
            default -> StandardCharsets.UTF_8;
        };
    }

    static Database open(Path path) throws IOException {
        FileChannel file = FileChannel.open(path, StandardOpenOption.READ);
        ByteBuffer header = ByteBuffer.allocate(100);
        while (header.hasRemaining() && file.read(header, header.position()) > 0) {
            // keep reading until the whole header is in
        }
        if (header.hasRemaining()) {
            file.close();
            throw new IOException("file is not a database");
        }
        return new Database(file, header.array());
    }

    /** Pages are numbered from 1. */
    Page page(int number) throws IOException {
        Page cached = cache.get(number);
        if (cached != null) {
            return cached;
        }
        ByteBuffer buffer = ByteBuffer.allocate(pageSize);
        long start = (long) (number - 1) * pageSize;
        while (buffer.hasRemaining()) {
            if (file.read(buffer, start + buffer.position()) < 0) {
                throw new IOException("page " + number + " is past the end of the file");
            }
        }
        Page page = new Page(number, buffer.array());
        cache.put(number, page);
        return page;
    }

    /** sqlite_schema is an ordinary table whose b-tree is rooted at page 1. */
    List<SchemaEntry> schema() throws IOException {
        List<SchemaEntry> entries = new ArrayList<>();
        new BTree(this).scanTable(1, (rowid, payload) -> {
            List<Object> row = Records.decode(payload, textEncoding);
            entries.add(new SchemaEntry(
                    (String) row.get(0), (String) row.get(1), (String) row.get(2),
                    row.get(3) == null ? 0 : ((Long) row.get(3)).intValue(),
                    (String) row.get(4)));
        });
        return entries;
    }

    @Override
    public void close() throws IOException {
        file.close();
    }
}
