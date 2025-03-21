using System.Globalization;
using System.Net.Sockets;

internal static class Program
{
    private const int DefaultPort = 4221;

    /// <summary>./your_program.sh [--directory &lt;dir&gt;]</summary>
    public static int Main(string[] args)
    {
        string? directory = null;
        for (int i = 0; i < args.Length; i++)
        {
            if (args[i] == "--directory" && i + 1 < args.Length)
            {
                directory = args[++i];
            }
            else
            {
                Console.Error.WriteLine("usage: ./your_program.sh [--directory <dir>]");
                return 1;
            }
        }

        // PORT is only for running several servers side by side locally; CodeCrafters uses 4221.
        string? portSetting = Environment.GetEnvironmentVariable("PORT");
        int port = string.IsNullOrEmpty(portSetting) ? DefaultPort : int.Parse(portSetting, CultureInfo.InvariantCulture);

        try
        {
            new Server(new Routes(directory)).Serve(port);
        }
        catch (SocketException e)
        {
            Console.Error.WriteLine("Server stopped: " + e.Message);
            return 1;
        }
        return 0;
    }
}
