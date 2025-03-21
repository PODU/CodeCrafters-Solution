using System.Net.Sockets;

/// <summary>Accepts TCP connections and serves HTTP requests on them, one thread per connection.</summary>
internal sealed class Server
{
    private const int IdleTimeoutMillis = 30_000;

    private readonly Routes routes;

    public Server(Routes routes)
    {
        this.routes = routes;
    }

    public void Serve(int port)
    {
        // Create listens on both IPv4 and IPv6 where the OS allows it, so "localhost" works either way.
        TcpListener listener = TcpListener.Create(port);
        // The tester restarts the program often. Without SO_REUSEADDR, binding
        // can fail while the previous run's sockets are still winding down.
        listener.Server.SetSocketOption(SocketOptionLevel.Socket, SocketOptionName.ReuseAddress, true);
        listener.Start();
        try
        {
            Console.WriteLine("Listening on port " + port);
            while (true)
            {
                Socket socket = listener.AcceptSocket();
                // Each connection blocks on its reads, so it gets a thread of its own.
                new Thread(() => HandleConnection(socket)) { IsBackground = true }.Start();
            }
        }
        finally
        {
            listener.Stop();
        }
    }

    private void HandleConnection(Socket socket)
    {
        using (socket)
        {
            try
            {
                socket.ReceiveTimeout = IdleTimeoutMillis;
                var stream = new NetworkStream(socket);
                var input = new BufferedStream(stream);
                var output = new BufferedStream(stream);
                while (true)
                {
                    Request? request;
                    try
                    {
                        request = Request.Read(input);
                    }
                    catch (Request.BadRequest e)
                    {
                        new Response(e.Status).Header("Connection", "close").WriteTo(output, true);
                        return;
                    }
                    if (request == null)
                    {
                        return; // the client hung up
                    }

                    bool keepAlive = request.KeepAlive();
                    Response response;
                    try
                    {
                        response = routes.Handle(request);
                        if (response.HasBody && Routes.AcceptsGzip(request))
                        {
                            response.Gzip();
                        }
                    }
                    catch (Exception e) when (e is IOException or UnauthorizedAccessException)
                    {
                        Console.Error.WriteLine($"Error handling {request.Method} {request.Target}: {e.Message}");
                        response = new Response(500);
                    }
                    if (!keepAlive)
                    {
                        response.Header("Connection", "close");
                    }
                    else if (request.Version == "HTTP/1.0")
                    {
                        response.Header("Connection", "keep-alive"); // 1.0 clients need to be told it stays open
                    }
                    response.WriteTo(output, request.Method != "HEAD");
                    if (!keepAlive)
                    {
                        return;
                    }
                }
            }
            catch (IOException)
            {
                // Nothing came in for a while (the receive timeout surfaces as an IOException),
                // or the client went away mid-request or mid-response. Either way, let it go.
            }
        }
    }
}
