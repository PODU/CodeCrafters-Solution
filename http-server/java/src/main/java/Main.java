import java.io.IOException;
import java.nio.file.Path;

public class Main {
    private static final int PORT = 4221;

    /** ./your_program.sh [--directory <dir>] */
    public static void main(String[] args) {
        Path directory = null;
        for (int i = 0; i < args.length; i++) {
            if (args[i].equals("--directory") && i + 1 < args.length) {
                directory = Path.of(args[++i]);
            } else {
                System.err.println("usage: ./your_program.sh [--directory <dir>]");
                System.exit(1);
            }
        }

        try {
            new Server(new Routes(directory)).serve(PORT);
        } catch (IOException e) {
            System.err.println("Server stopped: " + e.getMessage());
            System.exit(1);
        }
    }
}
