using System.Net.Http.Headers;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;

/// <summary>
/// Talks to an OpenAI-compatible chat completions endpoint (OpenRouter by default).
/// https://openrouter.ai/docs/api/api-reference/chat/create-a-chat-completion
/// </summary>
internal sealed class ChatClient
{
    public const string Model = "anthropic/claude-haiku-4.5";
    private const int Attempts = 3;

    private readonly HttpClient http = new(new SocketsHttpHandler { ConnectTimeout = TimeSpan.FromSeconds(20) })
    {
        Timeout = TimeSpan.FromMinutes(3),
    };
    private readonly string endpoint;
    private readonly string apiKey;

    public ChatClient(string baseUrl, string apiKey)
    {
        endpoint = Regex.Replace(baseUrl, "/+$", "") + "/chat/completions";
        this.apiKey = apiKey;
    }

    public async Task<JsonObject> Complete(JsonArray messages, JsonArray tools)
    {
        byte[] body = RequestBody(messages, tools);

        IOException? lastFailure = null;
        for (int attempt = 1; attempt <= Attempts; attempt++)
        {
            using var request = new HttpRequestMessage(HttpMethod.Post, endpoint);
            request.Headers.TryAddWithoutValidation("Authorization", "Bearer " + apiKey);
            request.Content = new ByteArrayContent(body);
            request.Content.Headers.ContentType = new MediaTypeHeaderValue("application/json");

            using HttpResponseMessage response = await http.SendAsync(request);
            int status = (int)response.StatusCode;
            string text = await response.Content.ReadAsStringAsync();
            // Rate limits and server hiccups are worth another try. Anything else is our mistake.
            if (status == 429 || status >= 500)
            {
                lastFailure = new IOException("model request failed with HTTP " + status + ": " + text);
                await Task.Delay(1000 * attempt);
                continue;
            }
            if (status != 200)
            {
                throw new IOException("model request failed with HTTP " + status + ": " + text);
            }
            JsonNode? reply = Frontmatter.IsBlank(text) ? null : JsonNode.Parse(text);
            // OpenRouter can report an error inside a 200 response.
            if (reply is JsonObject replyObject && replyObject["error"] is JsonNode error)
            {
                throw new IOException("model returned an error: " + error.ToJsonString(Tools.Json));
            }
            if (Tools.Field(reply, "choices") is not JsonArray choices || choices.Count == 0)
            {
                throw new IOException("model response has no choices: " + text);
            }
            return Tools.Field(choices[0], "message") as JsonObject ?? new JsonObject();
        }
        throw lastFailure!;
    }

    /// <summary>{"model": ..., "messages": [...], "tools": [...]}, with tools left out when there are none.</summary>
    private static byte[] RequestBody(JsonArray messages, JsonArray tools)
    {
        using var stream = new MemoryStream();
        using (var writer = new Utf8JsonWriter(stream, new JsonWriterOptions { Encoder = Tools.Json.Encoder }))
        {
            writer.WriteStartObject();
            writer.WriteString("model", Model);
            writer.WritePropertyName("messages");
            messages.WriteTo(writer, Tools.Json);
            if (tools.Count > 0)
            {
                writer.WritePropertyName("tools");
                tools.WriteTo(writer, Tools.Json);
            }
            writer.WriteEndObject();
        }
        return stream.ToArray();
    }
}
