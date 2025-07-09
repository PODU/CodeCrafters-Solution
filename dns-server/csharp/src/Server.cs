using System.Net;
using System.Net.Sockets;

/// <summary>Listens for DNS queries over UDP and answers each one on its own task.</summary>
internal sealed class Server
{
    /// <summary>Handed out when there's no upstream server to ask.</summary>
    private static readonly byte[] PlaceholderAddress = [8, 8, 8, 8];
    private const long PlaceholderTtl = 60;
    private const int NotImplemented = 4;
    private const int FormatError = 1;
    private const int ServerFailure = 2; // the upstream server never replied

    private readonly Forwarder? forwarder; // null means answer everything ourselves

    public Server(Forwarder? forwarder)
    {
        this.forwarder = forwarder;
    }

    public async Task ServeAsync(int port)
    {
        // This constructor makes a dual-mode IPv6 socket where the OS allows it, so IPv4 clients work too.
        using var socket = new Socket(SocketType.Dgram, ProtocolType.Udp);
        IPAddress any = socket.AddressFamily == AddressFamily.InterNetworkV6 ? IPAddress.IPv6Any : IPAddress.Any;
        socket.Bind(new IPEndPoint(any, port));
        Console.WriteLine("Listening on UDP port " + port);

        var anyone = new IPEndPoint(any, 0);
        byte[] buffer = new byte[4096];
        while (true)
        {
            SocketReceiveFromResult received;
            try
            {
                received = await socket.ReceiveFromAsync(buffer.AsMemory(), SocketFlags.None, anyone);
            }
            catch (SocketException e) when (e.SocketErrorCode is SocketError.ConnectionReset or SocketError.MessageSize)
            {
                // On Windows, a reply to a client that has gone away comes back as a "connection reset"
                // on the next receive, and a packet too big for the buffer is an error rather than
                // being cut short. Neither should stop the server.
                continue;
            }
            byte[] request = buffer.AsSpan(0, received.ReceivedBytes).ToArray();
            EndPoint client = received.RemoteEndPoint;
            // Forwarding can take a while, so don't make other clients wait behind it.
            _ = Task.Run(() => RespondAsync(socket, request, client));
        }
    }

    private async Task RespondAsync(Socket socket, byte[] request, EndPoint client)
    {
        try
        {
            byte[]? reply = await AnswerAsync(request);
            if (reply != null)
            {
                await socket.SendToAsync(reply.AsMemory(), SocketFlags.None, client);
            }
        }
        catch (Exception e) when (e is IOException or SocketException or ArgumentException)
        {
            // ArgumentException: a name that parsed but can't be written back out (see Message.WriteName).
            Console.Error.WriteLine($"Couldn't answer {client}: {e.Message}");
        }
    }

    /// <summary>Builds the reply to one request, or returns null when it's too broken to reply to.</summary>
    private async Task<byte[]?> AnswerAsync(byte[] request)
    {
        Message query;
        try
        {
            query = Message.Parse(request, request.Length);
        }
        catch (Message.MalformedException)
        {
            // We can still say "format error", as long as there's an ID to reply to.
            if (request.Length < 2)
            {
                return null;
            }
            int id = (request[0] << 8) | request[1];
            return Reply(id, 0, false, FormatError, [], []);
        }

        Header header = query.Header;
        if (header.Response)
        {
            return null; // someone sent us a reply; answering it could start an endless back-and-forth
        }
        if (header.Opcode != 0)
        {
            // Only standard queries (opcode 0) are supported.
            return Reply(header.Id, header.Opcode, header.RecursionDesired, NotImplemented, query.Questions, []);
        }

        if (forwarder != null)
        {
            return await ForwardAsync(forwarder, header, query.Questions);
        }
        List<ResourceRecord> answers = query.Questions.SelectMany(PlaceholderAnswers).ToList();
        return Reply(header.Id, 0, header.RecursionDesired, 0, query.Questions, answers);
    }

    /// <summary>Relays what the upstream server said, including "no such name" and other failures.</summary>
    private static async Task<byte[]> ForwardAsync(Forwarder forwarder, Header header, IReadOnlyList<Question> questions)
    {
        // Ask about every question at once, so that several questions take no
        // longer than one. The answers still go out in question order.
        Task<Message?>[] pending =
            questions.Select(question => forwarder.ResolveAsync(question, header.RecursionDesired)).ToArray();
        Message?[] replies;
        try
        {
            replies = await Task.WhenAll(pending);
        }
        catch (Exception e)
        {
            throw new IOException("couldn't resolve a question", e);
        }
        // One reply has room for one response code, so report the first thing that went wrong.
        int responseCode = replies.Select(reply => reply?.Header.ResponseCode ?? ServerFailure)
                                  .FirstOrDefault(code => code != 0);
        bool recursionAvailable = replies.Any(reply => reply is { Header.RecursionAvailable: true });
        List<ResourceRecord> answers = replies.SelectMany(reply => reply?.Answers ?? []).ToList();
        return Reply(header.Id, 0, header.RecursionDesired, responseCode, questions, answers, recursionAvailable);
    }

    /// <summary>With nobody to ask, A questions get a fixed address.</summary>
    private static IReadOnlyList<ResourceRecord> PlaceholderAnswers(Question question)
    {
        if (question.Type == Message.TypeA && question.QuestionClass == Message.ClassIn)
        {
            return [new ResourceRecord(question.Name, Message.TypeA, Message.ClassIn, PlaceholderTtl, PlaceholderAddress)];
        }
        return [];
    }

    private static byte[] Reply(int id, int opcode, bool recursionDesired, int responseCode,
                                IReadOnlyList<Question> questions, IReadOnlyList<ResourceRecord> answers,
                                bool recursionAvailable = false)
    {
        var header = new Header(id, true, opcode, false, false, recursionDesired, recursionAvailable, responseCode);
        return new Message(header, questions, answers, [], []).ToBytes();
    }
}
