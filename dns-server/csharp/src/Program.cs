using System.Globalization;
using System.Net;
using System.Net.Sockets;

internal static class Program
{
    private const int DefaultPort = 2053;

    /// <summary>./your_program.sh [--resolver &lt;ip&gt;:&lt;port&gt;]</summary>
    public static async Task<int> Main(string[] args)
    {
        Forwarder? forwarder = null;
        for (int i = 0; i < args.Length; i++)
        {
            if (args[i] == "--resolver" && i + 1 < args.Length)
            {
                forwarder = new Forwarder(ParseAddress(args[++i]));
            }
            else
            {
                Console.Error.WriteLine("usage: ./your_program.sh [--resolver <ip>:<port>]");
                return 1;
            }
        }

        // PORT is only for running several servers side by side locally; CodeCrafters uses 2053.
        string? portSetting = Environment.GetEnvironmentVariable("PORT");
        int port = string.IsNullOrEmpty(portSetting) ? DefaultPort : int.Parse(portSetting, CultureInfo.InvariantCulture);

        try
        {
            await new Server(forwarder).ServeAsync(port);
        }
        catch (SocketException e)
        {
            Console.Error.WriteLine("Server stopped: " + e.Message);
            return 1;
        }
        return 0;
    }

    /// <summary>"1.2.3.4:53". The port is split off at the last colon.</summary>
    private static IPEndPoint ParseAddress(string address)
    {
        int colon = address.LastIndexOf(':');
        if (colon < 0)
        {
            return new IPEndPoint(Resolve(address), 53);
        }
        // Like Java's Integer.parseInt: an optional sign, then digits, and nothing else.
        int port = int.Parse(address[(colon + 1)..], NumberStyles.AllowLeadingSign, CultureInfo.InvariantCulture);
        return new IPEndPoint(Resolve(address[..colon]), port);
    }

    /// <summary>The host is looked up once, here, preferring IPv4 the way Java's InetSocketAddress does.</summary>
    private static IPAddress Resolve(string host)
    {
        IPAddress[] addresses = Dns.GetHostAddresses(host);
        return addresses.FirstOrDefault(a => a.AddressFamily == AddressFamily.InterNetwork) ?? addresses[0];
    }
}
