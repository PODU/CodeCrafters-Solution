import java.io.EOFException;
import java.io.IOException;
import java.io.InputStream;
import java.io.UncheckedIOException;
import java.nio.ByteBuffer;
import java.nio.channels.FileChannel;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.StandardOpenOption;
import java.util.List;
import java.util.function.Consumer;

/**
 * The append-only file: every write, in the same format clients send it, so it
 * can be replayed after a restart. A manifest next to it says which file is the
 * one currently being written to.
 */
final class Aof {
    private final FileChannel channel;
    private final boolean syncEveryWrite;

    private Aof(FileChannel channel, boolean syncEveryWrite) {
        this.channel = channel;
        this.syncEveryWrite = syncEveryWrite;
    }

    /** Sets up the directory, manifest and file if they're missing, and replays whatever is already there. */
    static Aof open(Config config, Consumer<List<String>> replay) throws IOException {
        Path directory = Path.of(config.get("dir"), config.get("appenddirname"));
        String baseName = config.get("appendfilename");
        Path manifest = directory.resolve(baseName + ".manifest");

        String fileName;
        if (Files.exists(manifest)) {
            fileName = incrementalFileIn(manifest, baseName);
        } else {
            Files.createDirectories(directory);
            fileName = baseName + ".1.incr.aof";
            Files.write(directory.resolve(fileName), new byte[0]);
            Files.writeString(manifest, "file " + fileName + " seq 1 type i\n");
        }

        Path file = directory.resolve(fileName);
        if (Files.exists(file)) {
            replayFrom(file, replay);
        }
        FileChannel channel = FileChannel.open(file,
                StandardOpenOption.CREATE, StandardOpenOption.WRITE, StandardOpenOption.APPEND);
        return new Aof(channel, "always".equalsIgnoreCase(config.get("appendfsync")));
    }

    void append(List<String> command) {
        try {
            channel.write(ByteBuffer.wrap(Resp.bulkArray(command)));
            if (syncEveryWrite) {
                // "always" means it must be on disk before the client hears back.
                channel.force(false);
            }
        } catch (IOException e) {
            throw new UncheckedIOException("couldn't write to the append-only file", e);
        }
    }

    /** Manifest lines look like: file appendonly.aof.1.incr.aof seq 1 type i */
    private static String incrementalFileIn(Path manifest, String baseName) throws IOException {
        String found = null;
        for (String line : Files.readAllLines(manifest)) {
            String[] words = line.trim().split("\\s+");
            String name = null;
            String type = null;
            for (int i = 0; i + 1 < words.length; i += 2) {
                if (words[i].equals("file")) {
                    name = words[i + 1];
                } else if (words[i].equals("type")) {
                    type = words[i + 1];
                }
            }
            if ("i".equals(type) && name != null) {
                found = name; // if there are several, the last one is the newest
            }
        }
        return found != null ? found : baseName + ".1.incr.aof";
    }

    private static void replayFrom(Path file, Consumer<List<String>> replay) throws IOException {
        try (InputStream in = Files.newInputStream(file)) {
            RespReader reader = new RespReader(in);
            List<String> command;
            while ((command = reader.readCommand()) != null) {
                if (!command.isEmpty()) {
                    replay.accept(command);
                }
            }
        } catch (EOFException e) {
            // A crash can leave half a command at the end. Everything before it still counts.
        }
    }
}
