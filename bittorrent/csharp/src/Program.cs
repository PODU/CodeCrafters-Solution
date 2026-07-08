using System.Globalization;
using System.Net;
using System.Net.Sockets;
using System.Text;

internal static class Program
{
    // Magnet links don't tell us the file size, but trackers want a "left" value, and any non-zero one does.
    private const long UnknownLength = 999;

    public static int Main(string[] args)
    {
        // Lines end in "\n" even on Windows, and no BOM, so the output is byte-for-byte what the tester expects.
        var stdout = new StreamWriter(Console.OpenStandardOutput(), new UTF8Encoding(false)) { AutoFlush = true, NewLine = "\n" };
        Console.SetOut(stdout);

        if (args.Length < 2)
        {
            Console.Error.WriteLine("Usage: ./your_program.sh <command> [args...]");
            return 1;
        }

        try
        {
            switch (args[0])
            {
                case "decode":
                    Console.WriteLine(ToJson(Bencode.Decode(Encoding.UTF8.GetBytes(args[1]))));
                    break;
                case "info":
                    Console.WriteLine(Torrent.FromFile(args[1]).Describe());
                    break;
                case "peers":
                {
                    Torrent torrent = Torrent.FromFile(args[1]);
                    foreach (IPEndPoint peer in Tracker.Peers(torrent.TrackerUrl, torrent.InfoHash, torrent.Length))
                    {
                        Console.WriteLine(Tracker.Describe(peer));
                    }
                    break;
                }
                case "handshake":
                {
                    Torrent torrent = Torrent.FromFile(args[1]);
                    using PeerConnection connection = PeerConnection.Open(ParsePeer(args[2]), torrent.InfoHash, false);
                    Console.WriteLine("Peer ID: " + Torrent.Hex(connection.RemotePeerId));
                    break;
                }
                case "download_piece":
                {
                    Torrent torrent = Torrent.FromFile(args[3]);
                    DownloaderFor(torrent, false).DownloadPiece(int.Parse(args[4], CultureInfo.InvariantCulture), args[2]);
                    break;
                }
                case "download":
                {
                    Torrent torrent = Torrent.FromFile(args[3]);
                    DownloaderFor(torrent, false).DownloadAll(args[2]);
                    break;
                }
                case "magnet_parse":
                {
                    Magnet magnet = Magnet.Parse(args[1]);
                    Console.WriteLine("Tracker URL: " + (magnet.TrackerUrl ?? "null"));
                    Console.WriteLine("Info Hash: " + Torrent.Hex(magnet.InfoHash));
                    break;
                }
                case "magnet_handshake":
                    MagnetHandshake(Magnet.Parse(args[1]));
                    break;
                case "magnet_info":
                    Console.WriteLine(MagnetTorrent(Magnet.Parse(args[1])).Describe());
                    break;
                case "magnet_download_piece":
                {
                    Torrent torrent = MagnetTorrent(Magnet.Parse(args[3]));
                    DownloaderFor(torrent, true).DownloadPiece(int.Parse(args[4], CultureInfo.InvariantCulture), args[2]);
                    break;
                }
                case "magnet_download":
                {
                    Torrent torrent = MagnetTorrent(Magnet.Parse(args[3]));
                    DownloaderFor(torrent, true).DownloadAll(args[2]);
                    break;
                }
                default:
                    Console.Error.WriteLine("Unknown command: " + args[0]);
                    return 1;
            }
            return 0;
        }
        catch (Exception e) when (IsExpected(e))
        {
            Console.Error.WriteLine("Error: " + e.Message);
            return 1;
        }
    }

    // Bad input or network trouble, as opposed to bugs.
    private static bool IsExpected(Exception e) =>
        e is IOException or ArgumentException or FormatException or OverflowException
            or SocketException or HttpRequestException or OperationCanceledException or UnauthorizedAccessException;

    private static Downloader DownloaderFor(Torrent torrent, bool withExtensions) =>
        new(torrent, Tracker.Peers(torrent.TrackerUrl, torrent.InfoHash, torrent.Length), withExtensions);

    private static void MagnetHandshake(Magnet magnet)
    {
        foreach (IPEndPoint peer in Tracker.Peers(magnet.TrackerUrl, magnet.InfoHash, UnknownLength))
        {
            try
            {
                using PeerConnection connection = PeerConnection.Open(peer, magnet.InfoHash, true);
                connection.ExchangeExtensionHandshakes();
                Console.WriteLine("Peer ID: " + Torrent.Hex(connection.RemotePeerId));
                if (connection.RemoteMetadataExtensionId is int id)
                {
                    Console.WriteLine("Peer Metadata Extension ID: " + id);
                }
                return;
            }
            catch (Exception e) when (e is IOException or SocketException)
            {
                Console.Error.WriteLine("Skipping peer " + Tracker.Describe(peer) + ": " + e.Message);
            }
        }
        throw new IOException("couldn't complete a handshake with any peer");
    }

    /// <summary>Turns a magnet link into a full torrent by asking peers for the info dictionary, one peer at a time.</summary>
    private static Torrent MagnetTorrent(Magnet magnet)
    {
        foreach (IPEndPoint peer in Tracker.Peers(magnet.TrackerUrl, magnet.InfoHash, UnknownLength))
        {
            try
            {
                using PeerConnection connection = PeerConnection.Open(peer, magnet.InfoHash, true);
                connection.ExchangeExtensionHandshakes();
                return Torrent.FromInfo(magnet.TrackerUrl!, connection.FetchMetadata(magnet.InfoHash), magnet.InfoHash);
            }
            catch (Exception e) when (e is IOException or SocketException)
            {
                Console.Error.WriteLine("Skipping peer " + Tracker.Describe(peer) + ": " + e.Message);
            }
        }
        throw new IOException("no peer would give us the torrent's metadata");
    }

    private static IPEndPoint ParsePeer(string text)
    {
        int colon = text.LastIndexOf(':');
        string host = text[..colon];
        int port = int.Parse(text[(colon + 1)..], CultureInfo.InvariantCulture);
        if (!IPAddress.TryParse(host, out IPAddress? address))
        {
            IPAddress[] addresses = Dns.GetHostAddresses(host);
            address = addresses.FirstOrDefault(a => a.AddressFamily == AddressFamily.InterNetwork) ?? addresses[0];
        }
        return new IPEndPoint(address, port);
    }

    // Printed the way Gson prints it: compact, no HTML escaping. Byte strings are shown as UTF-8 text.
    private static string ToJson(object value)
    {
        var json = new StringBuilder();
        WriteJson(value, json);
        return json.ToString();
    }

    private static void WriteJson(object value, StringBuilder json)
    {
        switch (value)
        {
            case byte[] bytes:
                WriteJsonString(Encoding.UTF8.GetString(bytes), json);
                break;
            case long number:
                json.Append(number.ToString(CultureInfo.InvariantCulture));
                break;
            case IDictionary<string, object> map:
                json.Append('{');
                bool first = true;
                foreach (var (key, item) in map)
                {
                    if (!first)
                    {
                        json.Append(',');
                    }
                    first = false;
                    // Keys were kept as Latin-1 to preserve their bytes. Read those bytes as UTF-8 for display.
                    WriteJsonString(Encoding.UTF8.GetString(Encoding.Latin1.GetBytes(key)), json);
                    json.Append(':');
                    WriteJson(item, json);
                }
                json.Append('}');
                break;
            case List<object> list:
                json.Append('[');
                for (int i = 0; i < list.Count; i++)
                {
                    if (i > 0)
                    {
                        json.Append(',');
                    }
                    WriteJson(list[i], json);
                }
                json.Append(']');
                break;
            default:
                throw new ArgumentException("can't print a " + value.GetType().Name + " as JSON");
        }
    }

    private static void WriteJsonString(string text, StringBuilder json)
    {
        json.Append('"');
        foreach (char c in text)
        {
            switch (c)
            {
                case '"': json.Append("\\\""); break;
                case '\\': json.Append("\\\\"); break;
                case '\t': json.Append("\\t"); break;
                case '\b': json.Append("\\b"); break;
                case '\n': json.Append("\\n"); break;
                case '\r': json.Append("\\r"); break;
                case '\f': json.Append("\\f"); break;
                case (char)0x2028: json.Append("\\u2028"); break;
                case (char)0x2029: json.Append("\\u2029"); break;
                default:
                    if (c < 0x20)
                    {
                        json.Append("\\u").Append(((int)c).ToString("x4"));
                    }
                    else
                    {
                        json.Append(c);
                    }
                    break;
            }
        }
        json.Append('"');
    }
}
