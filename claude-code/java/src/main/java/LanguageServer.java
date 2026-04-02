import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import com.fasterxml.jackson.databind.node.ObjectNode;

import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.HashMap;
import java.util.Iterator;
import java.util.Map;

/**
 * Code navigation through the course's language server, using the supplied
 * LSPClient for transport. This class owns the document messages: which files
 * the server has open, and at which version.
 */
final class LanguageServer {
    private final ObjectMapper json;
    private final LSPClient client;
    /** ".py" -> "python", from the server's configuration. */
    private final Map<String, String> extensionToLanguage = new HashMap<>();
    /** The version last sent for each open document, keyed by URI. */
    private final Map<String, Integer> openDocuments = new HashMap<>();

    private LanguageServer(ObjectMapper json, LSPClient client, JsonNode configuration) {
        this.json = json;
        this.client = client;
        Iterator<Map.Entry<String, JsonNode>> mapping = configuration.path("extensionToLanguage").fields();
        while (mapping.hasNext()) {
            Map.Entry<String, JsonNode> entry = mapping.next();
            extensionToLanguage.put(entry.getKey(), entry.getValue().asText());
        }
    }

    /** Connects when the course transport is available (CODECRAFTERS_LSP_URL is set), otherwise returns null. */
    static LanguageServer connectIfAvailable(ObjectMapper json) throws Exception {
        if (System.getenv("CODECRAFTERS_LSP_URL") == null) {
            return null;
        }
        LSPClient client = new LSPClient();
        JsonNode configuration = json.readTree(client.call("configuration", "{}"));
        return new LanguageServer(json, client, configuration);
    }

    /**
     * Runs a definition or references lookup. line and character are one-based,
     * as the tool advertises them; the protocol counts from zero. The server's
     * answer is returned as it came, so the model sees the real URIs and ranges.
     */
    String navigate(String operation, Path file, int line, int character) throws Exception {
        String method = switch (operation) {
            case "goToDefinition" -> "textDocument/definition";
            case "findReferences" -> "textDocument/references";
            default -> throw new IllegalArgumentException("unknown LSP operation: " + operation);
        };
        if (line < 1 || character < 1) {
            throw new IllegalArgumentException("line and character are one-based, so both must be at least 1");
        }
        String uri = ensureOpen(file);

        ObjectNode params = json.createObjectNode();
        params.putObject("textDocument").put("uri", uri);
        params.putObject("position").put("line", line - 1).put("character", character - 1);
        if (method.equals("textDocument/references")) {
            // Include the definition itself, so the model sees every place that names the symbol.
            params.putObject("context").put("includeDeclaration", true);
        }
        return client.call("request", message(method, params));
    }

    /**
     * Tells the server a file changed on disk after a Write, so later lookups see
     * the new code. Open documents get didChange with the next version; others are
     * opened now with their new contents. Files the server doesn't handle are skipped.
     */
    void fileWritten(Path file, String contents) throws Exception {
        String language = languageOf(file);
        if (language == null) {
            return;
        }
        String uri = file.toUri().toString();
        Integer version = openDocuments.get(uri);
        if (version == null) {
            open(uri, language, contents);
            return;
        }
        ObjectNode params = json.createObjectNode();
        params.putObject("textDocument").put("uri", uri).put("version", version + 1);
        // Full synchronization: the whole new text, with no range.
        params.putArray("contentChanges").addObject().put("text", contents);
        client.call("notify", message("textDocument/didChange", params));
        openDocuments.put(uri, version + 1);
    }

    /** Sends didOpen with the file's current contents unless the server already has it. Returns its URI. */
    private String ensureOpen(Path file) throws Exception {
        String uri = file.toUri().toString();
        if (!openDocuments.containsKey(uri)) {
            String language = languageOf(file);
            if (language == null) {
                throw new IllegalArgumentException("the language server doesn't handle " + file.getFileName());
            }
            open(uri, language, Files.readString(file, StandardCharsets.UTF_8));
        }
        return uri;
    }

    private void open(String uri, String language, String text) throws Exception {
        ObjectNode params = json.createObjectNode();
        params.putObject("textDocument")
                .put("uri", uri)
                .put("languageId", language)
                .put("version", 1)
                .put("text", text);
        client.call("notify", message("textDocument/didOpen", params));
        openDocuments.put(uri, 1); // only once the server has really received it
    }

    private String languageOf(Path file) {
        String name = file.getFileName().toString();
        int dot = name.lastIndexOf('.');
        return dot < 0 ? null : extensionToLanguage.get(name.substring(dot));
    }

    private String message(String method, ObjectNode params) throws Exception {
        ObjectNode message = json.createObjectNode();
        message.put("method", method);
        message.set("params", params);
        return json.writeValueAsString(message);
    }
}
