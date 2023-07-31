import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.HexFormat;
import java.util.List;

/**
 * Writes .git/index, the staging area, after a checkout. Without it, real git
 * thinks every file was deleted. Format: https://git-scm.com/docs/index-format (version 2).
 */
final class Index {
    record Entry(String path, String mode, String hash, long size) { }

    private Index() { }

    static void write(Repository repository, List<Entry> entries) throws IOException {
        List<Entry> sorted = new ArrayList<>(entries);
        sorted.sort((a, b) -> Arrays.compareUnsigned(
                a.path().getBytes(StandardCharsets.UTF_8), b.path().getBytes(StandardCharsets.UTF_8)));

        ByteArrayOutputStream out = new ByteArrayOutputStream();
        out.writeBytes("DIRC".getBytes(StandardCharsets.US_ASCII));
        out.writeBytes(int32(2));
        out.writeBytes(int32(sorted.size()));

        for (Entry entry : sorted) {
            byte[] name = entry.path().getBytes(StandardCharsets.UTF_8);
            ByteBuffer fixed = ByteBuffer.allocate(62);
            // ctime, mtime, device, inode, owner and group are left at zero. Git sees
            // the stat data doesn't match, checks the contents instead, and fills it in.
            fixed.position(24);
            fixed.putInt(Integer.parseInt(entry.mode(), 8));
            fixed.putInt(0).putInt(0); // uid, gid
            fixed.putInt((int) entry.size());
            fixed.put(HexFormat.of().parseHex(entry.hash()));
            fixed.putShort((short) Math.min(name.length, 0xFFF));
            out.writeBytes(fixed.array());
            out.writeBytes(name);
            // Each entry is NUL-padded to a multiple of 8 bytes, with at least one NUL.
            int padding = 8 - ((62 + name.length) % 8);
            out.writeBytes(new byte[padding]);
        }

        out.writeBytes(Repository.sha1(out.toByteArray())); // the file ends with a checksum of everything before it
        Files.write(repository.gitDirectory.resolve("index"), out.toByteArray());
    }

    private static byte[] int32(int value) {
        return ByteBuffer.allocate(4).putInt(value).array();
    }
}
