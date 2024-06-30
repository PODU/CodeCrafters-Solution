import java.io.FileDescriptor;
import java.io.FileOutputStream;
import java.io.PrintStream;
import java.nio.charset.StandardCharsets;

public class Main {
    public static void main(String[] args) {
        // The default System.out buffers, which is no good for a prompt with no
        // newline after it. Going straight to the file descriptor fixes that.
        System.setOut(new PrintStream(new FileOutputStream(FileDescriptor.out), true, StandardCharsets.UTF_8));
        System.setErr(new PrintStream(new FileOutputStream(FileDescriptor.err), true, StandardCharsets.UTF_8));

        // Ctrl-C goes to everything in the foreground process group, us included.
        // It should kill the running command and leave the shell alone.
        sun.misc.Signal.handle(new sun.misc.Signal("INT"), signal -> { });

        System.exit(new Shell().run());
    }
}
