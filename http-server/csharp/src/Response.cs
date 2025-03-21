using System.IO.Compression;
using System.Text;

/// <summary>An HTTP response, built up and then written out in one go.</summary>
internal sealed class Response
{
    private static readonly Dictionary<int, string> Reasons = new()
    {
        [200] = "OK",
        [201] = "Created",
        [400] = "Bad Request",
        [403] = "Forbidden",
        [404] = "Not Found",
        [405] = "Method Not Allowed",
        [413] = "Content Too Large",
        [431] = "Request Header Fields Too Large",
        [500] = "Internal Server Error",
        [501] = "Not Implemented",
        [505] = "HTTP Version Not Supported",
    };

    private readonly int status;
    // Ordered, so headers go out in the order they were first set.
    private readonly OrderedDictionary<string, string> headers = new();
    private byte[] body = [];

    public Response(int status)
    {
        this.status = status;
    }

    /// <summary>
    /// text comes from the request, which is read as Latin-1 (one char per byte), so
    /// encoding it the same way sends back exactly the bytes the client sent.
    /// </summary>
    public static Response Text(string text)
    {
        return new Response(200).Body("text/plain", Encoding.Latin1.GetBytes(text));
    }

    public Response Header(string name, string value)
    {
        headers[name] = value;
        return this;
    }

    public Response Body(string contentType, byte[] content)
    {
        headers["Content-Type"] = contentType;
        body = content;
        return this;
    }

    /// <summary>Compresses the body with gzip. Content-Length, added when writing, then gives the compressed size.</summary>
    public Response Gzip()
    {
        var compressed = new MemoryStream();
        using (var gzip = new GZipStream(compressed, CompressionMode.Compress))
        {
            gzip.Write(body);
        }
        body = compressed.ToArray();
        headers["Content-Encoding"] = "gzip";
        return this;
    }

    public bool HasBody => body.Length > 0;

    /// <summary>A response to HEAD gets the same headers as GET would, but no body.</summary>
    public void WriteTo(Stream output, bool includeBody)
    {
        var head = new StringBuilder();
        head.Append("HTTP/1.1 ").Append(status).Append(' ').Append(Reasons.GetValueOrDefault(status, "Unknown")).Append("\r\n");
        foreach ((string name, string value) in headers)
        {
            head.Append(name).Append(": ").Append(value).Append("\r\n");
        }
        // Content-Length is always sent, even when it's 0. Without it, a client on a
        // kept-alive connection can't tell where this response ends and the next begins.
        head.Append("Content-Length: ").Append(body.Length).Append("\r\n");
        head.Append("\r\n");
        output.Write(Encoding.Latin1.GetBytes(head.ToString()));
        if (includeBody)
        {
            output.Write(body);
        }
        output.Flush();
    }
}
