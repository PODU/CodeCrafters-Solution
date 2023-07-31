import java.io.IOException;
import java.io.PrintStream;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.List;

public class Main {
    public static void main(String[] args) throws Exception {
        if (args.length == 0) {
            System.err.println("usage: ./your_program.sh <command> [<args>]");
            System.exit(1);
        }

        Repository repository = new Repository(Path.of("").toAbsolutePath());
        try {
            switch (args[0]) {
                case "init" -> {
                    repository.init("main");
                    System.out.println("Initialized git directory");
                }
                case "cat-file" -> catFile(repository, args[1], args[2]);
                case "hash-object" -> hashObject(repository, args);
                case "ls-tree" -> lsTree(repository, args);
                case "write-tree" -> {
                    String tree = Trees.writeTree(repository, repository.workTree);
                    // An empty work tree still has a tree: the empty one, as in git.
                    System.out.println(tree != null ? tree : repository.write("tree", new byte[0]));
                }
                case "commit-tree" -> commitTree(repository, args);
                case "clone" -> {
                    Path target = Path.of(args.length > 2 ? args[2] : defaultDirectoryFor(args[1])).toAbsolutePath();
                    Files.createDirectories(target);
                    new Clone(args[1]).into(target);
                }
                default -> {
                    System.err.println("Unknown command: " + args[0]);
                    System.exit(1);
                }
            }
        } catch (IOException e) {
            System.err.println("fatal: " + e.getMessage());
            System.exit(128); // what git itself exits with on fatal errors
        }
    }

    private static void catFile(Repository repository, String flag, String hash) throws IOException {
        Repository.GitObject object = repository.read(hash);
        PrintStream out = System.out;
        switch (flag) {
            case "-t" -> out.println(object.type());
            case "-s" -> out.println(object.content().length);
            case "-p" -> {
                if (object.type().equals("tree")) {
                    printTree(repository, object, false);
                } else {
                    // No newline of our own: blob contents come out exactly as stored.
                    out.write(object.content());
                    out.flush();
                }
            }
            default -> throw new IOException("unknown cat-file option " + flag);
        }
    }

    private static void hashObject(Repository repository, String[] args) throws IOException {
        boolean write = args[1].equals("-w");
        byte[] content = Files.readAllBytes(Path.of(args[args.length - 1]));
        System.out.println(write ? repository.write("blob", content) : Repository.hash("blob", content));
    }

    private static void lsTree(Repository repository, String[] args) throws IOException {
        boolean namesOnly = args[1].equals("--name-only");
        Repository.GitObject tree = repository.read(args[args.length - 1]);
        if (!tree.type().equals("tree")) {
            throw new IOException("not a tree object");
        }
        printTree(repository, tree, namesOnly);
    }

    private static void printTree(Repository repository, Repository.GitObject tree, boolean namesOnly) {
        for (Trees.Entry entry : Trees.parse(tree.content())) {
            if (namesOnly) {
                System.out.println(entry.name());
            } else {
                // The stored mode for a directory is 40000, but ls-tree pads it to six digits.
                String mode = String.format("%6s", entry.mode()).replace(' ', '0');
                String type = entry.isTree() ? "tree" : entry.mode().equals("160000") ? "commit" : "blob";
                System.out.println(mode + " " + type + " " + entry.hash() + "\t" + entry.name());
            }
        }
    }

    /** commit-tree <tree> [-p <parent>]... -m <message> */
    private static void commitTree(Repository repository, String[] args) throws IOException {
        String tree = args[1];
        List<String> parents = new ArrayList<>();
        StringBuilder message = new StringBuilder();
        for (int i = 2; i < args.length; i++) {
            if (args[i].equals("-p")) {
                parents.add(args[++i]);
            } else if (args[i].equals("-m")) {
                // Several -m flags become separate paragraphs, the way git does it.
                if (!message.isEmpty()) {
                    message.append("\n\n");
                }
                message.append(args[++i]);
            }
        }
        System.out.println(Commits.commit(repository, tree, parents, message.toString()));
    }

    /** Like git: https://github.com/user/project.git clones into "project". */
    private static String defaultDirectoryFor(String url) {
        String name = url.replaceAll("/+$", "");
        name = name.substring(name.lastIndexOf('/') + 1);
        return name.endsWith(".git") ? name.substring(0, name.length() - 4) : name;
    }
}
