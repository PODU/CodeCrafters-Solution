using System.Globalization;
using System.Text;

/// <summary>
/// The endpoints:
///   GET  /                  200, empty
///   GET  /echo/{text}       the text back, as text/plain
///   GET  /user-agent        the User-Agent header back
///   GET  /files/{name}      a file from the --directory
///   POST /files/{name}      saves the body as a file in the --directory
/// HEAD works wherever GET does.
/// </summary>
internal sealed class Routes
{
    private readonly string? directory; // null when --directory wasn't given

    public Routes(string? directory)
    {
        this.directory = directory == null ? null : Path.TrimEndingDirectorySeparator(Path.GetFullPath(directory));
    }

    public Response Handle(Request request)
    {
        string path = request.Path;
        string method = request.Method == "HEAD" ? "GET" : request.Method;

        if (path == "/")
        {
            return method == "GET" ? new Response(200) : NotAllowed("GET, HEAD");
        }
        if (path.StartsWith("/echo/", StringComparison.Ordinal))
        {
            return method == "GET" ? Response.Text(path["/echo/".Length..]) : NotAllowed("GET, HEAD");
        }
        if (path == "/user-agent")
        {
            if (method != "GET")
            {
                return NotAllowed("GET, HEAD");
            }
            return Response.Text(request.Header("User-Agent") ?? "");
        }
        if (path.StartsWith("/files/", StringComparison.Ordinal) && directory != null)
        {
            return method switch
            {
                "GET" => ReadFile(path["/files/".Length..]),
                "POST" => WriteFile(path["/files/".Length..], request.Body),
                _ => NotAllowed("GET, HEAD, POST"),
            };
        }
        return new Response(404);
    }

    private Response ReadFile(string name)
    {
        string? file = Resolve(name);
        if (file == null || !File.Exists(file))
        {
            return new Response(404);
        }
        try
        {
            return new Response(200).Body("application/octet-stream", File.ReadAllBytes(file));
        }
        catch (Exception deletedJustNow) when (deletedJustNow is FileNotFoundException or DirectoryNotFoundException)
        {
            return new Response(404);
        }
    }

    private Response WriteFile(string name, byte[] content)
    {
        string? file = Resolve(name);
        if (file == null || Directory.Exists(file))
        {
            return new Response(403);
        }
        Directory.CreateDirectory(Path.GetDirectoryName(file)!);
        File.WriteAllBytes(file, content);
        return new Response(201);
    }

    /// <summary>
    /// Maps a name from the URL to a file in the directory. Returns null for
    /// names that would escape it, like "../../etc/passwd".
    /// </summary>
    private string? Resolve(string name)
    {
        string? decoded = PercentDecode(name);
        if (string.IsNullOrEmpty(decoded) || decoded.Contains('\0'))
        {
            return null;
        }
        string file;
        try
        {
            // GetFullPath normalizes away "." and "..". A trailing separator is dropped too,
            // so "a/" names the file "a", as it would in Java.
            file = Path.TrimEndingDirectorySeparator(Path.GetFullPath(Path.Combine(directory!, decoded)));
        }
        catch (Exception e) when (e is ArgumentException or NotSupportedException or PathTooLongException)
        {
            return null;
        }
        // Compare whole path components, so "/files2" doesn't count as inside "/files".
        string inside = Path.EndsInDirectorySeparator(directory!) ? directory! : directory + Path.DirectorySeparatorChar;
        return file.StartsWith(inside, StringComparison.Ordinal) && file.Length > inside.Length ? file : null;
    }

    /// <summary>
    /// Turns %2F and friends back into characters. Returns null if an escape is broken.
    /// Names without escapes go through the UTF-8 decode too, or a raw "é" would become "Ã©".
    /// </summary>
    private static string? PercentDecode(string text)
    {
        var output = new byte[text.Length];
        int length = 0;
        for (int i = 0; i < text.Length; i++)
        {
            char c = text[i];
            if (c == '%')
            {
                if (i + 2 >= text.Length)
                {
                    return null;
                }
                int high = Request.HexDigit(text[i + 1]);
                int low = Request.HexDigit(text[i + 2]);
                if (high < 0 || low < 0)
                {
                    return null;
                }
                output[length++] = (byte)(high << 4 | low);
                i += 2;
            }
            else
            {
                output[length++] = (byte)c;
            }
        }
        return Encoding.UTF8.GetString(output, 0, length);
    }

    private static Response NotAllowed(string allowed)
    {
        return new Response(405).Header("Allow", allowed);
    }

    /// <summary>
    /// Picks gzip if the client's Accept-Encoding lists it, like "deflate, gzip;q=0.8".
    /// A q of 0 means "not this one".
    /// </summary>
    public static bool AcceptsGzip(Request request)
    {
        string? accepted = request.Header("Accept-Encoding");
        if (accepted == null)
        {
            return false;
        }
        foreach (string entry in accepted.Split(','))
        {
            string[] parts = entry.Split(';');
            if (parts[0].Trim().ToLowerInvariant() != "gzip")
            {
                continue;
            }
            for (int i = 1; i < parts.Length; i++)
            {
                string parameter = parts[i].Trim().ToLowerInvariant();
                if (parameter.StartsWith("q=", StringComparison.Ordinal))
                {
                    return double.TryParse(parameter[2..], NumberStyles.Float, CultureInfo.InvariantCulture, out double q) && q > 0;
                }
            }
            return true;
        }
        return false;
    }
}
