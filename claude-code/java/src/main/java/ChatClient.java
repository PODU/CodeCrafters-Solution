import com.fasterxml.jackson.databind.JsonNode;
import com.fasterxml.jackson.databind.ObjectMapper;
import com.fasterxml.jackson.databind.node.ArrayNode;
import com.fasterxml.jackson.databind.node.ObjectNode;

import java.io.IOException;
import java.net.URI;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.time.Duration;

/**
 * Talks to an OpenAI-compatible chat completions endpoint (OpenRouter by default).
 * https://openrouter.ai/docs/api/api-reference/chat/create-a-chat-completion
 */
final class ChatClient {
    static final String MODEL = "anthropic/claude-haiku-4.5";
    private static final int ATTEMPTS = 3;

    private final ObjectMapper json;
    private final HttpClient http = HttpClient.newBuilder().connectTimeout(Duration.ofSeconds(20)).build();
    private final String endpoint;
    private final String apiKey;

    ChatClient(ObjectMapper json, String baseUrl, String apiKey) {
        this.json = json;
        this.endpoint = baseUrl.replaceAll("/+$", "") + "/chat/completions";
        this.apiKey = apiKey;
    }

    /** Sends the conversation so far and returns the assistant's next message. */
    JsonNode complete(ArrayNode messages, ArrayNode tools) throws IOException, InterruptedException {
        ObjectNode body = json.createObjectNode();
        body.put("model", MODEL);
        body.set("messages", messages);
        if (!tools.isEmpty()) {
            body.set("tools", tools);
        }
        HttpRequest request = HttpRequest.newBuilder(URI.create(endpoint))
                .timeout(Duration.ofMinutes(3))
                .header("Authorization", "Bearer " + apiKey)
                .header("Content-Type", "application/json")
                .POST(HttpRequest.BodyPublishers.ofString(json.writeValueAsString(body)))
                .build();

        IOException lastError = null;
        for (int attempt = 1; attempt <= ATTEMPTS; attempt++) {
            HttpResponse<String> response = http.send(request, HttpResponse.BodyHandlers.ofString());
            int status = response.statusCode();
            // Rate limits and server hiccups are worth another try. Anything else is our mistake.
            if (status == 429 || status >= 500) {
                lastError = new IOException("model request failed with HTTP " + status + ": " + response.body());
                Thread.sleep(1000L * attempt);
                continue;
            }
            if (status != 200) {
                throw new IOException("model request failed with HTTP " + status + ": " + response.body());
            }
            JsonNode reply = json.readTree(response.body());
            // OpenRouter can report an error inside a 200 response.
            if (reply.hasNonNull("error")) {
                throw new IOException("model returned an error: " + reply.get("error"));
            }
            JsonNode choices = reply.path("choices");
            if (!choices.isArray() || choices.isEmpty()) {
                throw new IOException("model response has no choices: " + response.body());
            }
            return choices.get(0).path("message");
        }
        throw lastError;
    }
}
