using System.Net;
using System.Net.Sockets;

namespace CodecraftersRedis;

/// <summary>Accepts connections and gives each one its own thread.</summary>
public sealed class Server
{
    private readonly Config _config;
    private readonly Commands _commands;

    public Server(Config config, Commands commands)
    {
        _config = config;
        _commands = commands;
    }

    public void Run()
    {
        var listener = new TcpListener(IPAddress.Any, _config.Port);
        // The tester restarts us constantly, and this stops "address already in use".
        listener.Server.SetSocketOption(SocketOptionLevel.Socket, SocketOptionName.ReuseAddress, true);
        listener.Start();

        string? replicaOf = _config.ReplicaOf;
        if (replicaOf != null)
        {
            string[] master = replicaOf.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries);
            var link = new ReplicaLink(master[0], int.Parse(master[1]), _config.Port, _commands);
            StartThread(link.Run);
        }

        while (true)
        {
            var socket = listener.AcceptTcpClient();
            StartThread(() => Serve(socket));
        }
    }

    private void Serve(TcpClient socket)
    {
        Client? client = null;
        try
        {
            using (socket)
            {
                socket.NoDelay = true;
                var stream = socket.GetStream();
                client = new Client(stream, _commands.Acl.PasswordlessLogin());
                var reader = new RespReader(stream);

                List<string>? command;
                while ((command = reader.ReadCommand()) != null)
                {
                    if (command.Count == 0)
                    {
                        continue;
                    }
                    byte[]? reply = _commands.Handle(client, command);
                    if (reply != null)
                    {
                        client.Send(reply);
                    }
                }
            }
        }
        catch (Exception)
        {
            // A client vanishing mid-command is routine. Just let it go.
        }
        finally
        {
            if (client != null)
            {
                _commands.Disconnected(client);
            }
        }
    }

    private static void StartThread(ThreadStart task)
    {
        var thread = new Thread(task) { IsBackground = true };
        thread.Start();
    }
}
