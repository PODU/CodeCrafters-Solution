import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.node.ArrayNode;
import com.fasterxml.jackson.databind.node.ObjectNode;

import java.io.File;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.NoSuchFileException;
import java.nio.file.Path;
import java.util.concurrent.TimeUnit;

/** The file and shell tools: their specifications for the model, and what they do when called. */
final class Tools {
    private static final long BASH_TIMEOUT_SECONDS = 120;
    private static final int MAX_OUTPUT = 100_000;

    private final Path workingDirectory;
    private final LanguageServer languageServer; // null when there's no server to keep in sync

    Tools(Path workingDirectory, LanguageServer languageServer) {
        this.workingDirectory = workingDirectory;
        this.languageServer = languageServer;
    }

    void addSpecifications(ArrayNode tools) {
        ObjectNode read = function(tools, "Read", "Read and return the contents of a file");
        stringProperty(read, "file_path", "Absolute path, or a path relative to the agent's current working directory.");
        required(read, "file_path");

        ObjectNode write = function(tools, "Write", "Write content to a file");
        stringProperty(write, "file_path", "Absolute path, or a path relative to the agent's current working directory.");
        stringProperty(write, "content", "The content to write to the file");
        required(write, "file_path", "content");

        ObjectNode bash = function(tools, "Bash", "Execute a shell command");
        stringProperty(bash, "command", "The command to execute");
        required(bash, "command");

        if (languageServer != null) {
            ObjectNode lsp = function(tools, "LSP",
                    "Returns raw language-server results with file URIs and zero-based UTF-16 ranges.");
            ObjectNode properties = (ObjectNode) lsp.get("properties");
            properties.putObject("operation").put("type", "string")
                    .putArray("enum").add("goToDefinition").add("findReferences");
            stringProperty(lsp, "filePath", "Absolute path, or a path relative to the agent's current working directory.");
            properties.putObject("line").put("type", "integer").put("minimum", 1)
                    .put("description", "1-based line number of the symbol.");
            properties.putObject("character").put("type", "integer").put("minimum", 1)
                    .put("description", "1-based character offset in UTF-16 code units (same as character count for ASCII).");
            required(lsp, "operation", "filePath", "line", "character");
        }
    }

    /** Adds {"type": "function", "function": {...}} and returns its empty "parameters" schema to fill in. */
    static ObjectNode function(ArrayNode tools, String name, String description) {
        ObjectNode function = tools.addObject().put("type", "function").putObject("function");
        function.put("name", name).put("description", description);
        ObjectNode parameters = function.putObject("parameters").put("type", "object");
        parameters.putObject("properties");
        return parameters;
    }

    static void stringProperty(ObjectNode parameters, String name, String description) {
        ((ObjectNode) parameters.get("properties")).putObject(name).put("type", "string").put("description", description);
    }

    static void required(ObjectNode parameters, String... names) {
        ArrayNode required = parameters.putArray("required");
        for (String name : names) {
            required.add(name);
        }
    }

    /** Runs one of this class's tools, or returns null if the name isn't one of them. */
    String run(String name, JsonNode arguments) throws Exception {
        return switch (name.toLowerCase()) {
            case "read" -> read(path(arguments, "file_path"));
            case "write" -> write(path(arguments, "file_path"), text(arguments, "content"));
            case "bash" -> bash(text(arguments, "command"));
            case "lsp" -> {
                if (languageServer == null) {
                    yield "Error: no language server is configured";
                }
                yield languageServer.navigate(text(arguments, "operation"), path(arguments, "filePath"),
                        arguments.path("line").asInt(0), arguments.path("character").asInt(0));
            }
            default -> null;
        };
    }

    /** The contents exactly as they are, so the model can quote them. */
    private String read(Path file) throws IOException {
        try {
            return Files.readString(file, StandardCharsets.UTF_8);
        } catch (NoSuchFileException e) {
            return "Error: file not found: " + file;
        }
    }

    private String write(Path file, String content) throws Exception {
        if (file.getParent() != null) {
            Files.createDirectories(file.getParent());
        }
        Files.writeString(file, content, StandardCharsets.UTF_8);
        // The file is saved first, so the server is told about what's really on disk.
        if (languageServer != null) {
            languageServer.fileWritten(file, content);
        }
        return "Wrote " + content.getBytes(StandardCharsets.UTF_8).length + " bytes to " + file;
    }

    /** Runs the command with bash in the working directory. stdout and stderr come back together. */
    private String bash(String command) throws IOException, InterruptedException {
        Process process = new ProcessBuilder("bash", "-c", command)
                .directory(workingDirectory.toFile())
                .redirectErrorStream(true)
                .redirectInput(ProcessBuilder.Redirect.from(new File(nullDevice()))) // commands can't wait on our stdin
                .start();
        // Read on another thread, so a chatty command can't fill the pipe and stall.
        StringBuilder output = new StringBuilder();
        Thread reader = Thread.startVirtualThread(() -> {
            try {
                output.append(new String(process.getInputStream().readAllBytes(), StandardCharsets.UTF_8));
            } catch (IOException ignored) {
                // the process went away; whatever was read so far is kept
            }
        });
        if (!process.waitFor(BASH_TIMEOUT_SECONDS, TimeUnit.SECONDS)) {
            process.destroyForcibly();
            reader.join(1000);
            return truncate(output.toString()) + "\nError: command timed out after " + BASH_TIMEOUT_SECONDS + " seconds";
        }
        reader.join();
        String result = truncate(output.toString());
        int exitCode = process.exitValue();
        return exitCode == 0 ? result : result + (result.isEmpty() || result.endsWith("\n") ? "" : "\n") + "Exit code: " + exitCode;
    }

    private static String nullDevice() {
        return System.getProperty("os.name").toLowerCase().contains("win") ? "NUL" : "/dev/null";
    }

    private static String truncate(String output) {
        if (output.length() <= MAX_OUTPUT) {
            return output;
        }
        return output.substring(0, MAX_OUTPUT) + "\n... (output truncated, " + (output.length() - MAX_OUTPUT) + " more characters)";
    }

    private Path path(JsonNode arguments, String field) {
        return workingDirectory.resolve(text(arguments, field)).normalize();
    }

    static String text(JsonNode arguments, String field) {
        JsonNode value = arguments.get(field);
        if (value == null || value.isNull()) {
            throw new IllegalArgumentException("missing required argument: " + field);
        }
        return value.isTextual() ? value.asText() : value.toString();
    }
}
