import java.io.File;
import java.util.ArrayList;
import java.util.List;

/** Looks through the directories in PATH. */
final class PathSearch {
    private PathSearch() { }

    /** Full path of the first executable with this name, or null. */
    static String findExecutable(String name) {
        for (String directory : directories()) {
            File candidate = new File(directory, name);
            if (isExecutableFile(candidate)) {
                return candidate.getPath();
            }
        }
        return null;
    }

    static List<String> executablesStartingWith(String prefix) {
        List<String> names = new ArrayList<>();
        for (String directory : directories()) {
            // listFiles returns null for directories that don't exist, which PATH often has.
            File[] files = new File(directory).listFiles((dir, name) -> name.startsWith(prefix));
            if (files == null) {
                continue;
            }
            for (File file : files) {
                if (isExecutableFile(file)) {
                    names.add(file.getName());
                }
            }
        }
        return names;
    }

    static boolean isExecutableFile(File file) {
        return file.isFile() && file.canExecute();
    }

    private static String[] directories() {
        String path = System.getenv("PATH");
        return path == null ? new String[0] : path.split(File.pathSeparator);
    }
}
