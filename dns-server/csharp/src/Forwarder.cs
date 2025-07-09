using System.Net;
using System.Net.Sockets;

/// <summary>
/// Passes questions on to another DNS server. That server only answers
/// messages with a single question in them, so each question goes on its own.
/// </summary>
internal sealed class Forwarder
{
    // Clients usually give up after about two seconds, so leave time to answer them anyway.
    private const int TimeoutMillis = 1000;

    private readonly IPEndPoint upstream;

    public Forwarder(IPEndPoint upstream)
    {
        this.upstream = upstream;
    }

    /// <summary>The upstream server's reply to one question, or null if it never replied.</summary>
    public async Task<Message?> ResolveAsync(Question question, bool recursionDesired)
    {
        // A fresh ID for each query, so a late reply to some earlier query can't be mistaken for this one.
        int id = Random.Shared.Next(0x10000);
        var query = new Message(
            new Header(id, false, 0, false, false, recursionDesired, false, 0),
            [question], [], [], []);

        // Each query gets its own socket, so replies can't get mixed up between tasks.
        using var socket = new Socket(upstream.AddressFamily, SocketType.Dgram, ProtocolType.Udp);
        await socket.SendToAsync(query.ToBytes().AsMemory(), SocketFlags.None, upstream);
        byte[] buffer = new byte[4096];
        var anyone = new IPEndPoint(upstream.AddressFamily == AddressFamily.InterNetworkV6 ? IPAddress.IPv6Any : IPAddress.Any, 0);
        // One deadline for the whole wait, so stray packets don't get to stretch it.
        using var deadline = new CancellationTokenSource(TimeoutMillis);
        while (true)
        {
            int length;
            try
            {
                length = (await socket.ReceiveFromAsync(buffer.AsMemory(), SocketFlags.None, anyone, deadline.Token)).ReceivedBytes;
            }
            catch (OperationCanceledException)
            {
                return null;
            }
            catch (SocketException e) when (e.SocketErrorCode is SocketError.ConnectionReset or SocketError.MessageSize)
            {
                // Windows reports an unreachable upstream port, or an oversized packet, as an error
                // on the receive. Treat both like a stray packet and keep waiting until the deadline.
                continue;
            }
            Message reply;
            try
            {
                reply = Message.Parse(buffer, length);
            }
            catch (Message.MalformedException)
            {
                continue;
            }
            if (reply.Header.Response && reply.Header.Id == id)
            {
                return reply;
            }
        }
    }
}
