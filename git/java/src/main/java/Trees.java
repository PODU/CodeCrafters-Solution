import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.LinkOption;
import java.nio.file.Path;
import java.nio.file.attribute.PosixFileAttributeView;
import java.nio.file.attribute.PosixFilePermission;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.HexFormat;
import java.util.List;
import java.util.stream.Stream;

/** Tree objects: a directory listing of names, modes and the hashes of what they point to. */
final class Trees {
    static final String DIRECTORY = "40000";
    static final String FILE = "100644";
    static final String EXECUTABLE = "100755";
    static final String SYMLINK = "120000";

    record Entry(String mode, String name, String hash) {
        boolean isTree() {
            return mode.equals(DIRECTORY);
        }
    }

    private Trees() { }

    /** Entries are "<mode> <name>\0<20 raw hash bytes>", back to back with no separators. */
    static List<Entry> parse(byte[] content) {
        List<Entry> entries = new ArrayList<>();
        int position = 0;
        while (position < content.length) {
            int space = Repository.indexOf(content, (byte) ' ', position);
            int nul = Repository.indexOf(content, (byte) 0, space);
            String mode = new String(content, position, space - position, StandardCharsets.US_ASCII);
            String name = new String(content, space + 1, nul - space - 1, StandardCharsets.UTF_8);
            String hash = HexFormat.of().formatHex(Arrays.copyOfRange(content, nul + 1, nul + 21));
            entries.add(new Entry(mode, name, hash));
            position = nul + 21;
        }
        return entries;
    }

    /**
     * Snapshots a directory as a tree, writing blobs and subtrees as it goes.
     * Returns null for a directory with nothing to store: Git can't record empty directories.
     */
    static String writeTree(Repository repository, Path directory) throws IOException {
        List<Entry> entries = new ArrayList<>();
        List<Path> children;
        try (Stream<Path> listing = Files.list(directory)) {
            children = listing.toList();
        }

        for (Path child : children) {
            String name = child.getFileName().toString();
            if (name.equals(".git")) {
                continue;
            }
            if (Files.isSymbolicLink(child)) {
                byte[] target = Files.readSymbolicLink(child).toString().getBytes(StandardCharsets.UTF_8);
                entries.add(new Entry(SYMLINK, name, repository.write("blob", target)));
            } else if (Files.isDirectory(child, LinkOption.NOFOLLOW_LINKS)) {
                String subtree = writeTree(repository, child);
                if (subtree != null) {
                    entries.add(new Entry(DIRECTORY, name, subtree));
                }
            } else {
                String mode = isExecutable(child) ? EXECUTABLE : FILE;
                entries.add(new Entry(mode, name, repository.write("blob", Files.readAllBytes(child))));
            }
        }
        if (entries.isEmpty()) {
            return null;
        }
        return repository.write("tree", serialize(entries));
    }

    /**
     * Only trusts the execute bit where the file system really has one. On
     * Windows, Java calls every file executable, and git ignores the bit there too.
     */
    private static boolean isExecutable(Path file) throws IOException {
        PosixFileAttributeView posix = Files.getFileAttributeView(file, PosixFileAttributeView.class);
        return posix != null && posix.readAttributes().permissions().contains(PosixFilePermission.OWNER_EXECUTE);
    }

    private static byte[] serialize(List<Entry> entries) {
        // Git sorts by name, but compares a directory as if its name ended in "/".
        // So "foo.txt" sorts before the directory "foo", because '.' comes before '/'.
        List<Entry> sorted = new ArrayList<>(entries);
        sorted.sort((a, b) -> Arrays.compareUnsigned(sortKey(a), sortKey(b)));

        ByteArrayOutputStream out = new ByteArrayOutputStream();
        for (Entry entry : sorted) {
            out.writeBytes((entry.mode() + " " + entry.name()).getBytes(StandardCharsets.UTF_8));
            out.write(0);
            out.writeBytes(HexFormat.of().parseHex(entry.hash()));
        }
        return out.toByteArray();
    }

    private static byte[] sortKey(Entry entry) {
        return (entry.isTree() ? entry.name() + "/" : entry.name()).getBytes(StandardCharsets.UTF_8);
    }

    /**
     * Recreates a tree's files under a directory, and records each one for the
     * index. Used by clone to check out the work tree.
     */
    static void checkout(Repository repository, String treeHash, Path directory,
                         String prefix, List<Index.Entry> checkedOut) throws IOException {
        Files.createDirectories(directory);
        for (Entry entry : parse(repository.read(treeHash).content())) {
            Path target = directory.resolve(entry.name());
            String path = prefix + entry.name();
            switch (entry.mode()) {
                case DIRECTORY -> checkout(repository, entry.hash(), target, path + "/", checkedOut);
                case SYMLINK -> {
                    byte[] link = repository.read(entry.hash()).content();
                    Files.createSymbolicLink(target, Path.of(new String(link, StandardCharsets.UTF_8)));
                    checkedOut.add(new Index.Entry(path, entry.mode(), entry.hash(), link.length));
                }
                case "160000" -> {
                    Files.createDirectories(target); // a submodule: just leave an empty directory
                    checkedOut.add(new Index.Entry(path, entry.mode(), entry.hash(), 0));
                }
                default -> {
                    byte[] content = repository.read(entry.hash()).content();
                    Files.write(target, content);
                    if (entry.mode().equals(EXECUTABLE)) {
                        target.toFile().setExecutable(true);
                    }
                    checkedOut.add(new Index.Entry(path, entry.mode(), entry.hash(), content.length));
                }
            }
        }
    }
}
