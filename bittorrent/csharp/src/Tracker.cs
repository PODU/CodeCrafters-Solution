using System.Net;
using System.Text;

/// <summary>Asks an HTTP tracker which peers have the torrent.</summary>
internal static class Tracker
{
    private static readonly HttpClient Client = new(new SocketsHttpHandler
    {
        AllowAutoRedirect = true,
        ConnectTimeout = TimeSpan.FromSeconds(10),
    })
    {
        Timeout = TimeSpan.FromSeconds(20),
    };

    public static List<IPEndPoint> Peers(string? trackerUrl, byte[] infoHash, long bytesLeft)
    {
        if (string.IsNullOrEmpty(trackerUrl))
        {
            throw new ArgumentException("no tracker URL to ask for peers");
        }
        string query = "info_hash=" + PercentEncode(infoHash)
            + "&peer_id=" + PeerConnection.OurPeerIdText
            + "&port=6881&uploaded=0&downloaded=0"
            + "&left=" + bytesLeft
            + "&compact=1";
        var uri = new Uri(trackerUrl + (trackerUrl.Contains('?') ? "&" : "?") + query);

        using HttpResponseMessage response = Client.GetAsync(uri).GetAwaiter().GetResult();
        if (response.StatusCode != HttpStatusCode.OK)
        {
            throw new IOException("tracker answered with HTTP " + (int)response.StatusCode);
        }
        byte[] body = response.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult();

        var answer = Torrent.Dictionary(Bencode.Decode(body));
        if (answer.TryGetValue("failure reason", out object? reason) && reason is byte[] reasonBytes)
        {
            throw new IOException("tracker refused: " + Encoding.UTF8.GetString(reasonBytes));
        }
        return DecodeCompactPeers((byte[])answer["peers"]);
    }

    /// <summary>Compact format: 6 bytes per peer, a 4-byte IPv4 address then a 2-byte big-endian port.</summary>
    private static List<IPEndPoint> DecodeCompactPeers(byte[] compact)
    {
        var peers = new List<IPEndPoint>();
        for (int i = 0; i + 6 <= compact.Length; i += 6)
        {
            var address = new IPAddress(compact.AsSpan(i, 4));
            int port = (compact[i + 4] << 8) | compact[i + 5];
            peers.Add(new IPEndPoint(address, port));
        }
        return peers;
    }

    /// <summary>URL-encodes raw bytes. The info hash is binary, so a text encoder won't do.</summary>
    private static string PercentEncode(byte[] bytes)
    {
        var encoded = new StringBuilder();
        foreach (byte b in bytes)
        {
            char c = (char)b;
            bool unreserved = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')
                || c == '-' || c == '_' || c == '.' || c == '~';
            if (unreserved)
            {
                encoded.Append(c);
            }
            else
            {
                encoded.Append('%').Append(b.ToString("X2"));
            }
        }
        return encoded.ToString();
    }

    public static string Describe(IPEndPoint peer) => peer.Address + ":" + peer.Port;
}
