using System.Net;

/// <summary>A magnet link: magnet:?xt=urn:btih:&lt;hex info hash&gt;&amp;dn=&lt;name&gt;&amp;tr=&lt;tracker url&gt;</summary>
internal sealed record Magnet(byte[] InfoHash, string? Name, string? TrackerUrl)
{
    private const string Prefix = "magnet:?";
    private const string HashPrefix = "urn:btih:";

    public static Magnet Parse(string link)
    {
        if (!link.StartsWith(Prefix, StringComparison.Ordinal))
        {
            throw new ArgumentException("not a magnet link: " + link);
        }
        byte[]? infoHash = null;
        string? name = null;
        string? tracker = null;
        foreach (string parameter in link[Prefix.Length..].Split('&'))
        {
            int equals = parameter.IndexOf('=');
            if (equals < 0)
            {
                continue;
            }
            string key = parameter[..equals];
            // Like Java's URLDecoder: %XX as UTF-8, and + means a space.
            string value = WebUtility.UrlDecode(parameter[(equals + 1)..]);
            switch (key)
            {
                case "xt":
                    if (value.StartsWith(HashPrefix, StringComparison.Ordinal))
                    {
                        infoHash = Convert.FromHexString(value[HashPrefix.Length..]);
                    }
                    break;
                case "dn":
                    name = value;
                    break;
                case "tr":
                    tracker ??= value; // we only use the first tracker
                    break;
            }
        }
        if (infoHash == null)
        {
            throw new ArgumentException("magnet link has no xt=urn:btih: info hash");
        }
        return new Magnet(infoHash, name, tracker);
    }
}
