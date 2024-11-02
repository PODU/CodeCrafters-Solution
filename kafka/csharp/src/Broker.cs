using System.Buffers.Binary;
using System.Net;
using System.Net.Sockets;

/// <summary>Every request starts with this header (version 2), then the API's own body.</summary>
record Request(short ApiKey, short ApiVersion, int CorrelationId, string? ClientId, WireReader Body);

/// <summary>
/// Listens for clients and answers their requests. Each connection gets its own
/// thread, and requests on one connection are answered in order.
/// </summary>
sealed class Broker(int port, string logDirectory)
{
    public const short ApiProduce = 0;
    public const short ApiFetch = 1;
    public const short ApiVersionsKey = 18;
    public const short ApiDescribeTopicPartitions = 75;

    // Kafka's own default for socket.request.max.bytes. Without a cap, one bad size
    // prefix makes us allocate up to 2GB and the whole broker dies of out of memory.
    private const int MaxRequestSize = 100 * 1024 * 1024;

    public void Run()
    {
        var listener = new TcpListener(IPAddress.Any, port);
        // The tester restarts us often, so don't trip over the old socket.
        listener.Server.SetSocketOption(SocketOptionLevel.Socket, SocketOptionName.ReuseAddress, true);
        listener.Start();
        while (true)
        {
            TcpClient client = listener.AcceptTcpClient();
            new Thread(() => Serve(client)) { IsBackground = true }.Start();
        }
    }

    private void Serve(TcpClient client)
    {
        using (client)
        {
            try
            {
                client.NoDelay = true;
                NetworkStream stream = client.GetStream();
                byte[] sizeBytes = new byte[4];
                while (ReadFully(stream, sizeBytes))
                {
                    int size = BinaryPrimitives.ReadInt32BigEndian(sizeBytes);
                    if (size < 0 || size > MaxRequestSize)
                    {
                        throw new InvalidDataException($"request size {size} is out of range");
                    }
                    byte[] message = new byte[size];
                    if (!ReadFully(stream, message))
                    {
                        return;
                    }

                    byte[] response = Respond(ParseHeader(message));
                    byte[] framed = new byte[4 + response.Length];
                    BinaryPrimitives.WriteInt32BigEndian(framed, response.Length);
                    response.CopyTo(framed, 4);
                    stream.Write(framed);
                }
                // The client hung up between requests, which is how connections normally end.
            }
            catch (Exception e) when (e is IOException or SocketException or InvalidDataException
                                          or ArgumentException or OverflowException)
            {
                Console.Error.WriteLine($"Dropping a connection: {e.Message}");
            }
        }
    }

    /// <summary>Fills the buffer, or returns false if the stream ends first.</summary>
    private static bool ReadFully(Stream stream, byte[] buffer)
    {
        try
        {
            stream.ReadExactly(buffer);
            return true;
        }
        catch (EndOfStreamException)
        {
            return false;
        }
    }

    private static Request ParseHeader(byte[] message)
    {
        var reader = new WireReader(message);
        short apiKey = reader.Int16();
        short apiVersion = reader.Int16();
        int correlationId = reader.Int32();
        string? clientId = reader.NullableString();
        reader.SkipTaggedFields();
        return new Request(apiKey, apiVersion, correlationId, clientId, reader);
    }

    /// <summary>The response without its size prefix: the response header, then the body.</summary>
    private byte[] Respond(Request request)
    {
        var response = new WireWriter().Int32(request.CorrelationId);
        switch (request.ApiKey)
        {
            // ApiVersions always uses the old response header with no tagged fields, so
            // that even a client that doesn't know which versions we speak can read it.
            case ApiVersionsKey:
                response.Bytes(ApiVersions.Respond(request));
                break;
            case ApiDescribeTopicPartitions:
                response.EmptyTaggedFields()
                    .Bytes(DescribeTopicPartitions.Respond(request, ClusterMetadata.Load(logDirectory)));
                break;
            case ApiFetch:
                response.EmptyTaggedFields()
                    .Bytes(Fetch.Respond(request, ClusterMetadata.Load(logDirectory), logDirectory));
                break;
            case ApiProduce:
                response.EmptyTaggedFields()
                    .Bytes(Produce.Respond(request, ClusterMetadata.Load(logDirectory), logDirectory));
                break;
            default:
                throw new InvalidDataException($"unsupported API key {request.ApiKey}");
        }
        return response.ToArray();
    }
}
