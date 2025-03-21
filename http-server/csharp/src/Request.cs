using System.Globalization;
using System.Text;

/// <summary>One parsed HTTP/1.x request. Header names are stored in lower case, since they're case-insensitive.</summary>
internal sealed record Request(string Method, string Target, string Version, IReadOnlyDictionary<string, string> Headers, byte[] Body)
{
    /// <summary>The request was malformed. Status is the error to answer with, usually 400.</summary>
    public sealed class BadRequest(int status, string message) : Exception(message)
    {
        public int Status { get; } = status;
    }

    private const int MaxLine = 8 * 1024;
    private const int MaxHeaders = 100;
    private const int MaxBody = 16 * 1024 * 1024;

    public string? Header(string name)
    {
        return Headers.GetValueOrDefault(name.ToLowerInvariant());
    }

    /// <summary>The path part of the target, without any "?query".</summary>
    public string Path
    {
        get
        {
            int question = Target.IndexOf('?');
            return question < 0 ? Target : Target[..question];
        }
    }

    /// <summary>
    /// Should the connection stay open after this request? HTTP/1.1 keeps it
    /// open unless told "close", and HTTP/1.0 closes it unless told "keep-alive".
    /// </summary>
    public bool KeepAlive()
    {
        string tokens = Header("Connection")?.ToLowerInvariant() ?? "";
        if (Version == "HTTP/1.0")
        {
            return tokens.Contains("keep-alive");
        }
        return !tokens.Contains("close");
    }

    /// <summary>Reads the next request, or returns null if the client closed the connection cleanly between requests.</summary>
    public static Request? Read(Stream input)
    {
        string? requestLine = ReadLine(input);
        // Some clients send stray blank lines between requests, and RFC 9112 says to skip them.
        while (requestLine != null && requestLine.Length == 0)
        {
            requestLine = ReadLine(input);
        }
        if (requestLine == null)
        {
            return null;
        }

        // Trailing spaces are dropped first, as Java's String.split drops trailing empty parts.
        string[] parts = requestLine.TrimEnd(' ').Split(' ');
        if (parts.Length != 3 || parts[0].Length == 0 || parts[1].Length == 0)
        {
            throw new BadRequest(400, "bad request line: " + requestLine);
        }
        string version = parts[2];
        if (version != "HTTP/1.1" && version != "HTTP/1.0")
        {
            throw new BadRequest(505, "unsupported version " + version);
        }

        var headers = new Dictionary<string, string>();
        while (true)
        {
            string line = ReadLine(input) ?? throw new BadRequest(400, "connection closed in the middle of the headers");
            if (line.Length == 0)
            {
                break; // a blank line ends the headers
            }
            if (headers.Count >= MaxHeaders)
            {
                throw new BadRequest(431, "too many headers");
            }
            int colon = line.IndexOf(':');
            if (colon <= 0)
            {
                throw new BadRequest(400, "bad header line: " + line);
            }
            string name = line[..colon].Trim().ToLowerInvariant();
            string value = line[(colon + 1)..].Trim();
            // A repeated header is the same as one header with the values joined by commas.
            headers[name] = headers.TryGetValue(name, out string? first) ? first + ", " + value : value;
        }

        return new Request(parts[0], parts[1], version, headers, ReadBody(input, headers));
    }

    private static byte[] ReadBody(Stream input, Dictionary<string, string> headers)
    {
        if (headers.TryGetValue("transfer-encoding", out string? transferEncoding))
        {
            if (!transferEncoding.Equals("chunked", StringComparison.OrdinalIgnoreCase))
            {
                throw new BadRequest(501, "unsupported transfer encoding " + transferEncoding);
            }
            return ReadChunked(input);
        }

        if (!headers.TryGetValue("content-length", out string? contentLength))
        {
            return [];
        }
        if (!long.TryParse(contentLength, NumberStyles.AllowLeadingSign, CultureInfo.InvariantCulture, out long length) || length < 0)
        {
            throw new BadRequest(400, "bad Content-Length: " + contentLength);
        }
        if (length > MaxBody)
        {
            throw new BadRequest(413, "body too big");
        }
        var body = new byte[length];
        if (input.ReadAtLeast(body, body.Length, throwOnEndOfStream: false) < length)
        {
            throw new BadRequest(400, "connection closed before the whole body arrived");
        }
        return body;
    }

    /// <summary>Chunked bodies are a series of "&lt;size in hex&gt;\r\n&lt;data&gt;\r\n", ending with a chunk of size 0.</summary>
    private static byte[] ReadChunked(Stream input)
    {
        var body = new MemoryStream();
        while (true)
        {
            string sizeLine = ReadLine(input) ?? throw new BadRequest(400, "connection closed in the middle of a chunked body");
            int semicolon = sizeLine.IndexOf(';'); // chunk extensions can follow the size; they're ignored
            string hex = (semicolon < 0 ? sizeLine : sizeLine[..semicolon]).Trim();
            int size = ParseHex(hex) ?? throw new BadRequest(400, "bad chunk size: " + sizeLine);
            if (size < 0 || body.Length + (long)size > MaxBody)
            {
                throw new BadRequest(413, "body too big");
            }
            if (size == 0)
            {
                // Optional trailer headers follow the last chunk, up to a blank line.
                string? trailer;
                do
                {
                    trailer = ReadLine(input);
                } while (trailer != null && trailer.Length != 0);
                return body.ToArray();
            }
            var chunk = new byte[size];
            if (input.ReadAtLeast(chunk, size, throwOnEndOfStream: false) < size)
            {
                throw new BadRequest(400, "connection closed in the middle of a chunk");
            }
            body.Write(chunk);
            ReadLine(input); // the CRLF after each chunk's data
        }
    }

    /// <summary>
    /// Parses a hex number with an optional sign, or returns null if it isn't one or doesn't fit
    /// in an int. int.Parse can't do this: it reads "FFFFFFFF" as -1 and doesn't allow a sign.
    /// </summary>
    private static int? ParseHex(string text)
    {
        bool negative = text.StartsWith('-');
        int start = negative || text.StartsWith('+') ? 1 : 0;
        if (start == text.Length)
        {
            return null;
        }
        long value = 0;
        for (int i = start; i < text.Length; i++)
        {
            int digit = HexDigit(text[i]);
            if (digit < 0)
            {
                return null;
            }
            value = value * 16 + digit;
            if (value > int.MaxValue)
            {
                return null;
            }
        }
        return (int)(negative ? -value : value);
    }

    public static int HexDigit(char c)
    {
        return c switch
        {
            >= '0' and <= '9' => c - '0',
            >= 'a' and <= 'f' => c - 'a' + 10,
            >= 'A' and <= 'F' => c - 'A' + 10,
            _ => -1,
        };
    }

    /// <summary>
    /// Reads one line, without its line ending. Lines should end in CRLF, but a bare
    /// LF is accepted too. Returns null at the end of the stream if nothing was read.
    /// </summary>
    private static string? ReadLine(Stream input)
    {
        var line = new MemoryStream();
        while (true)
        {
            int b = input.ReadByte();
            if (b < 0)
            {
                if (line.Length == 0)
                {
                    return null;
                }
                throw new BadRequest(400, "connection closed in the middle of a line");
            }
            if (b == '\n')
            {
                break;
            }
            line.WriteByte((byte)b);
            if (line.Length > MaxLine)
            {
                throw new BadRequest(431, "line too long");
            }
        }
        ReadOnlySpan<byte> bytes = line.GetBuffer().AsSpan(0, (int)line.Length);
        if (bytes.Length > 0 && bytes[^1] == '\r')
        {
            bytes = bytes[..^1];
        }
        return Encoding.Latin1.GetString(bytes);
    }
}
