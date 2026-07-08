using System.Buffers.Binary;
using System.Net;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text;

/// <summary>One TCP connection to one peer, speaking the BitTorrent peer protocol (BEP 3) and the extension protocol (BEP 10).</summary>
internal sealed class PeerConnection : IDisposable
{
    // Picked once per run. Letters and digits only, so it can go into the tracker URL as-is.
    public static readonly string OurPeerIdText = RandomPeerId();
    private static readonly byte[] OurPeerId = Encoding.ASCII.GetBytes(OurPeerIdText);

    private static readonly byte[] Protocol = Encoding.ASCII.GetBytes("BitTorrent protocol");
    private const int BlockSize = 16 * 1024;
    private const int MaxPendingRequests = 5;

    // The ID we ask peers to use when they send us ut_metadata messages. Any value from 1 to 255 works.
    private const int OurMetadataExtensionId = 16;

    // Message IDs from the spec.
    private const int Choke = 0;
    private const int Unchoke = 1;
    private const int Interested = 2;
    private const int Bitfield = 5;
    private const int Request = 6;
    private const int Piece = 7;
    private const int Extended = 20;

    private readonly record struct Message(int Id, byte[] Payload);

    private readonly Socket _socket;
    private readonly Stream _in;
    private readonly Stream _out;

    private byte[] _remotePeerId = [];
    private bool _remoteSupportsExtensions;
    private bool _sawBitfield;
    private bool _choked = true;
    private bool _sentInterested;

    private PeerConnection(Socket socket)
    {
        _socket = socket;
        var stream = new NetworkStream(socket, ownsSocket: false);
        _in = new BufferedStream(stream);
        _out = stream;
    }

    public byte[] RemotePeerId => _remotePeerId;

    /// <summary>The peer's ID for ut_metadata, or null if it doesn't support it.</summary>
    public int? RemoteMetadataExtensionId { get; private set; }

    /// <summary>Connects and does the opening handshake. With extensions on, we also say we speak BEP 10.</summary>
    public static PeerConnection Open(IPEndPoint peer, byte[] infoHash, bool withExtensions)
    {
        var socket = new Socket(peer.AddressFamily, SocketType.Stream, ProtocolType.Tcp);
        try
        {
            using (var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(10)))
            {
                try
                {
                    socket.ConnectAsync(peer, timeout.Token).AsTask().GetAwaiter().GetResult();
                }
                catch (OperationCanceledException)
                {
                    throw new IOException("connect timed out");
                }
                catch (SocketException e)
                {
                    throw new IOException(e.Message, e);
                }
            }
            socket.ReceiveTimeout = 30_000; // a peer that goes quiet this long isn't coming back
            socket.SendTimeout = 30_000;
            var connection = new PeerConnection(socket);
            connection.Handshake(infoHash, withExtensions);
            return connection;
        }
        catch
        {
            socket.Dispose();
            throw;
        }
    }

    private void Handshake(byte[] infoHash, bool withExtensions)
    {
        byte[] reserved = new byte[8];
        if (withExtensions)
        {
            reserved[5] = 0x10; // bit 20 from the right says "I support the extension protocol"
        }
        var hello = new MemoryStream();
        hello.WriteByte((byte)Protocol.Length);
        hello.Write(Protocol);
        hello.Write(reserved);
        hello.Write(infoHash);
        hello.Write(OurPeerId);
        _out.Write(hello.ToArray());
        _out.Flush();

        int protocolLength = ReadByte();
        byte[] protocol = ReadBytes(protocolLength);
        byte[] theirReserved = ReadBytes(8);
        byte[] theirInfoHash = ReadBytes(20);
        _remotePeerId = ReadBytes(20);
        if (!protocol.AsSpan().SequenceEqual(Protocol))
        {
            throw new IOException("peer didn't answer with a BitTorrent handshake");
        }
        if (!theirInfoHash.AsSpan().SequenceEqual(infoHash))
        {
            throw new IOException("peer is serving a different torrent");
        }
        _remoteSupportsExtensions = (theirReserved[5] & 0x10) != 0;
    }

    /// <summary>
    /// Waits for the peer's bitfield, then trades extension handshakes if the
    /// peer supports them. Afterwards we know which ID it wants for ut_metadata.
    /// </summary>
    public void ExchangeExtensionHandshakes()
    {
        while (!_sawBitfield)
        {
            NextMessage();
        }
        if (!_remoteSupportsExtensions)
        {
            return;
        }
        var m = Bencode.NewDictionary();
        m["ut_metadata"] = (long)OurMetadataExtensionId;
        var handshake = Bencode.NewDictionary();
        handshake["m"] = m;
        Send(Extended, [0, .. Bencode.Encode(handshake)]);
        while (RemoteMetadataExtensionId == null)
        {
            NextMessage();
        }
    }

    /// <summary>Asks for the torrent's info dictionary over ut_metadata (BEP 9), and checks it against the info hash.</summary>
    public IDictionary<string, object> FetchMetadata(byte[] infoHash)
    {
        if (RemoteMetadataExtensionId is not int remoteId)
        {
            throw new IOException("peer doesn't support the metadata extension");
        }
        var request = Bencode.NewDictionary();
        request["msg_type"] = 0L;
        request["piece"] = 0L;
        Send(Extended, [(byte)remoteId, .. Bencode.Encode(request)]);

        while (true)
        {
            Message message = NextMessage();
            if (message.Id != Extended || message.Payload.Length == 0 || message.Payload[0] != OurMetadataExtensionId)
            {
                continue;
            }
            // The payload is a bencoded header, and the metadata itself follows straight after it.
            byte[] body = message.Payload[1..];
            var header = Torrent.Dictionary(Bencode.DecodePrefix(body, out int headerEnd));
            if (!header.TryGetValue("msg_type", out object? type) || type is not long msgType || msgType != 1)
            {
                throw new IOException("peer rejected our metadata request");
            }
            byte[] metadata = body[headerEnd..];
            if (!Torrent.Sha1(metadata).AsSpan().SequenceEqual(infoHash))
            {
                throw new IOException("metadata from peer doesn't match the info hash");
            }
            return Torrent.Dictionary(Bencode.Decode(metadata));
        }
    }

    /// <summary>Downloads one piece in 16 KiB blocks, keeping a few requests in flight, and checks its hash.</summary>
    public byte[] DownloadPiece(int index, int size, byte[] expectedHash)
    {
        if (!_sentInterested)
        {
            Send(Interested, []);
            _sentInterested = true;
        }
        while (_choked)
        {
            NextMessage();
        }

        byte[] piece = new byte[size];
        int blockCount = (size + BlockSize - 1) / BlockSize;
        int requested = 0;
        int received = 0;
        while (received < blockCount)
        {
            // Asking for one block at a time means a round trip per block. A few at once keeps the pipe full.
            while (requested < blockCount && requested - received < MaxPendingRequests)
            {
                int offset = requested * BlockSize;
                byte[] payload = new byte[12];
                BinaryPrimitives.WriteInt32BigEndian(payload.AsSpan(0), index);
                BinaryPrimitives.WriteInt32BigEndian(payload.AsSpan(4), offset);
                BinaryPrimitives.WriteInt32BigEndian(payload.AsSpan(8), Math.Min(BlockSize, size - offset));
                Send(Request, payload);
                requested++;
            }

            Message message = NextMessage();
            if (message.Id == Choke)
            {
                throw new IOException("peer choked us mid-piece");
            }
            if (message.Id != Piece || message.Payload.Length < 8)
            {
                continue;
            }
            int pieceIndex = BinaryPrimitives.ReadInt32BigEndian(message.Payload.AsSpan(0));
            int begin = BinaryPrimitives.ReadInt32BigEndian(message.Payload.AsSpan(4));
            if (pieceIndex == index)
            {
                message.Payload.AsSpan(8).CopyTo(piece.AsSpan(begin));
                received++;
            }
        }

        if (!Torrent.Sha1(piece).AsSpan().SequenceEqual(expectedHash))
        {
            throw new IOException("piece " + index + " failed its hash check");
        }
        return piece;
    }

    /// <summary>
    /// Reads the next message, skipping keep-alives, and keeps track of the
    /// state messages (choke, unchoke, bitfield, extension handshake) along the way.
    /// </summary>
    private Message NextMessage()
    {
        while (true)
        {
            int length = BinaryPrimitives.ReadInt32BigEndian(ReadBytes(4));
            if (length == 0)
            {
                continue; // keep-alive
            }
            if (length < 0)
            {
                throw new IOException("peer sent a message with a negative length");
            }
            int id = ReadByte();
            byte[] payload = ReadBytes(length - 1); // TCP may hand over a block in pieces, so read until we have it all

            switch (id)
            {
                case Choke:
                    _choked = true;
                    break;
                case Unchoke:
                    _choked = false;
                    break;
                case Bitfield:
                    _sawBitfield = true;
                    break;
                case Extended:
                    if (payload.Length > 0 && payload[0] == 0)
                    {
                        RememberExtensionIds(payload);
                    }
                    break;
            }
            return new Message(id, payload);
        }
    }

    private void RememberExtensionIds(byte[] payload)
    {
        var handshake = Torrent.Dictionary(Bencode.Decode(payload[1..]));
        if (handshake.TryGetValue("m", out object? m) && m is IDictionary<string, object> extensions
            && extensions.TryGetValue("ut_metadata", out object? value) && value is long id)
        {
            RemoteMetadataExtensionId = (int)id;
        }
    }

    private void Send(int id, byte[] payload)
    {
        byte[] message = new byte[5 + payload.Length];
        BinaryPrimitives.WriteInt32BigEndian(message, payload.Length + 1);
        message[4] = (byte)id;
        payload.CopyTo(message, 5);
        _out.Write(message);
        _out.Flush();
    }

    private int ReadByte()
    {
        int b = _in.ReadByte();
        if (b < 0)
        {
            throw new EndOfStreamException("peer closed the connection");
        }
        return b;
    }

    private byte[] ReadBytes(int count)
    {
        byte[] buffer = new byte[count];
        try
        {
            _in.ReadExactly(buffer);
        }
        catch (EndOfStreamException)
        {
            throw new EndOfStreamException("peer closed the connection");
        }
        return buffer;
    }

    public void Dispose()
    {
        _in.Dispose();
        _socket.Dispose();
    }

    private static string RandomPeerId()
    {
        const string alphabet = "abcdefghijklmnopqrstuvwxyz0123456789";
        var id = new StringBuilder("-CS0001-"); // a client tag, as the common peer ID convention suggests
        while (id.Length < 20)
        {
            id.Append(alphabet[RandomNumberGenerator.GetInt32(alphabet.Length)]);
        }
        return id.ToString();
    }
}
