import java.util.ArrayList;
import java.util.List;

public class Main {
    private static final String USAGE = "Usage: ./your_program.sh [-E] [-o] [-r] [--color=WHEN] PATTERN [FILE...]";

    public static void main(String[] args) {
        Grep.Options options = new Grep.Options();
        String pattern = null;
        List<String> files = new ArrayList<>();
        boolean optionsOver = false;

        for (int i = 0; i < args.length; i++) {
            String arg = args[i];
            if (optionsOver || !arg.startsWith("-") || arg.equals("-")) {
                if (pattern == null) {
                    pattern = arg;
                } else {
                    files.add(arg);
                }
            } else if (arg.equals("--")) {
                optionsOver = true;
            } else if (arg.startsWith("--color")) {
                String when = arg.startsWith("--color=") ? arg.substring("--color=".length()) : "auto";
                if (!when.equals("always") && !when.equals("never") && !when.equals("auto")) {
                    fail("invalid argument '" + when + "' for '--color'");
                }
                options.color = when;
            } else if (arg.equals("-e") && i + 1 < args.length) {
                pattern = args[++i];
            } else {
                // Short flags can be bunched together, as in -oE.
                for (char flag : arg.substring(1).toCharArray()) {
                    switch (flag) {
                        case 'E' -> { } // extended syntax is the only kind we speak
                        case 'o' -> options.onlyMatching = true;
                        case 'r' -> options.recursive = true;
                        default -> fail("invalid option -- '" + flag + "'");
                    }
                }
            }
        }
        if (pattern == null) {
            fail(null);
        }

        Regex regex;
        try {
            regex = Regex.compile(pattern);
        } catch (IllegalArgumentException e) {
            System.err.println("grep: " + e.getMessage());
            System.exit(2);
            return;
        }

        // The matcher recurses once per character it walks over, so give it a big stack for long lines.
        Grep grep = new Grep(regex, options);
        int[] exitCode = new int[1];
        Thread worker = new Thread(null, () -> exitCode[0] = grep.run(files), "grep", 512L * 1024 * 1024);
        worker.start();
        try {
            worker.join();
        } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
        }
        System.exit(exitCode[0]);
    }

    private static void fail(String message) {
        if (message != null) {
            System.err.println("grep: " + message);
        }
        System.err.println(USAGE);
        System.exit(2);
    }
}
