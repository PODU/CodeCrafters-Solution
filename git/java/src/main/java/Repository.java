import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.util.HexFormat;
import java.util.zip.DataFormatException;
import java.util.zip.Deflater;
import java.util.zip.Inflater;

/**
 * The .git directory, and the object database inside it. Every object is stored
 * as its own zlib-compressed file, named after the SHA-1 of "<type> <size>\0<content>".
 */
final class Repository {
    record GitObject(String type, byte[] content) { }

    final Path workTree;
    final Path gitDirectory;

    Repository(Path workTree) {
        this.workTree = workTree;
        this.gitDirectory = workTree.resolve(".git");
    }

    void init(String branch) throws IOException {
        Files.createDirectories(gitDirectory.resolve("objects"));
        Files.createDirectories(gitDirectory.resolve("refs").resolve("heads"));
        Files.createDirectories(gitDirectory.resolve("refs").resolve("tags"));
        Files.writeString(gitDirectory.resolve("HEAD"), "ref: refs/heads/" + branch + "\n");
    }

    /** Stores an object, if it isn't already there, and returns its hash in hex. */
    String write(String type, byte[] content) throws IOException {
        byte[] stored = withHeader(type, content);
        String hash = HexFormat.of().formatHex(sha1(stored));
        Path file = objectPath(hash);
        if (!Files.exists(file)) {
            Files.createDirectories(file.getParent());
            Path tmp = Files.createTempFile(file.getParent(), "tmp_obj_", "");
            Files.write(tmp, deflate(stored));
            // Write somewhere else first and move it into place, so a crash can't leave half an object behind.
            Files.move(tmp, file, java.nio.file.StandardCopyOption.REPLACE_EXISTING);
        }
        return hash;
    }

    /** The hash an object would get, without storing it. */
    static String hash(String type, byte[] content) {
        return HexFormat.of().formatHex(sha1(withHeader(type, content)));
    }

    GitObject read(String hash) throws IOException {
        Path file = objectPath(hash);
        if (!Files.exists(file)) {
            throw new IOException("Not a valid object name " + hash);
        }
        byte[] stored = inflate(Files.readAllBytes(file));
        int space = indexOf(stored, (byte) ' ', 0);
        int nul = indexOf(stored, (byte) 0, space);
        String type = new String(stored, 0, space, StandardCharsets.US_ASCII);
        byte[] content = new byte[stored.length - nul - 1];
        System.arraycopy(stored, nul + 1, content, 0, content.length);
        return new GitObject(type, content);
    }

    void writeRef(String name, String hash) throws IOException {
        Path ref = gitDirectory.resolve(name);
        Files.createDirectories(ref.getParent());
        Files.writeString(ref, hash + "\n");
    }

    private Path objectPath(String hash) {
        // The first two hex digits become a directory, so no one directory ends up with millions of files.
        return gitDirectory.resolve("objects").resolve(hash.substring(0, 2)).resolve(hash.substring(2));
    }

    private static byte[] withHeader(String type, byte[] content) {
        byte[] header = (type + " " + content.length + "\0").getBytes(StandardCharsets.US_ASCII);
        byte[] stored = new byte[header.length + content.length];
        System.arraycopy(header, 0, stored, 0, header.length);
        System.arraycopy(content, 0, stored, header.length, content.length);
        return stored;
    }

    static byte[] sha1(byte[] data) {
        try {
            return MessageDigest.getInstance("SHA-1").digest(data);
        } catch (NoSuchAlgorithmException e) {
            throw new IllegalStateException("every JVM has SHA-1", e);
        }
    }

    private static byte[] deflate(byte[] data) {
        Deflater deflater = new Deflater();
        deflater.setInput(data);
        deflater.finish();
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        byte[] buffer = new byte[8192];
        while (!deflater.finished()) {
            out.write(buffer, 0, deflater.deflate(buffer));
        }
        deflater.end();
        return out.toByteArray();
    }

    private static byte[] inflate(byte[] data) throws IOException {
        Inflater inflater = new Inflater();
        inflater.setInput(data);
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        byte[] buffer = new byte[8192];
        try {
            while (!inflater.finished()) {
                int count = inflater.inflate(buffer);
                if (count == 0 && inflater.needsInput()) {
                    throw new IOException("object file is truncated");
                }
                out.write(buffer, 0, count);
            }
        } catch (DataFormatException e) {
            throw new IOException("object file is corrupt", e);
        } finally {
            inflater.end();
        }
        return out.toByteArray();
    }

    static int indexOf(byte[] data, byte target, int from) {
        for (int i = from; i < data.length; i++) {
            if (data[i] == target) {
                return i;
            }
        }
        return -1;
    }
}
