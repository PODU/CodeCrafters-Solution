using System.Text;

namespace CodecraftersRedis;

/// <summary>
/// Builds replies in the Redis wire format.
///
/// Strings in this server are Latin-1, where every char is exactly one byte.
/// Clients can send any bytes at all, and this way they come back out untouched.
/// </summary>
public static class Resp
{
    public static readonly byte[] Ok = Simple("OK");
    public static readonly byte[] NullBulk = Bytes("$-1\r\n");
    public static readonly byte[] NullArray = Bytes("*-1\r\n");
    public static readonly byte[] EmptyArray = Bytes("*0\r\n");

    public static byte[] Simple(string text) => Bytes("+" + text + "\r\n");

    public static byte[] Error(string message) => Bytes("-" + message + "\r\n");

    public static byte[] Integer(long value) => Bytes(":" + value + "\r\n");

    public static byte[] Bulk(string? text) =>
        text == null ? NullBulk : Bytes("$" + text.Length + "\r\n" + text + "\r\n");

    public static byte[] Array(IEnumerable<byte[]> items)
    {
        var list = items.ToList();
        var output = new MemoryStream();
        output.Write(Bytes("*" + list.Count + "\r\n"));
        foreach (var item in list)
        {
            output.Write(item);
        }
        return output.ToArray();
    }

    /// <summary>An array of bulk strings. That's also exactly how a command looks on the wire.</summary>
    public static byte[] BulkArray(IEnumerable<string> items) => Array(items.Select(item => Bulk(item)));

    public static byte[] Concat(IEnumerable<byte[]> parts)
    {
        var output = new MemoryStream();
        foreach (var part in parts)
        {
            output.Write(part);
        }
        return output.ToArray();
    }

    public static bool IsError(byte[]? reply) => reply != null && reply.Length > 0 && reply[0] == (byte)'-';

    public static byte[] Bytes(string text) => Encoding.Latin1.GetBytes(text);

    public static string Text(byte[] bytes) => Encoding.Latin1.GetString(bytes);
}

/// <summary>Reads commands off a connection, keeping count of the bytes for replication offsets.</summary>
public sealed class RespReader
{
    private readonly Stream _input;
    private readonly byte[] _buffer = new byte[16 * 1024];
    private int _position;
    private int _filled;

    public RespReader(Stream input)
    {
        _input = input;
    }

    public long BytesRead { get; private set; }

    /// <summary>The next command as a list of arguments, or null once the other side hangs up.</summary>
    public List<string>? ReadCommand()
    {
        int first = Read();
        if (first == -1)
        {
            return null;
        }
        if (first != '*')
        {
            // An "inline" command, which is what you get from typing into telnet or nc.
            string line = (char)first + ReadLine();
            return line.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries).ToList();
        }

        int count = int.Parse(ReadLine());
        var args = new List<string>(Math.Max(count, 0));
        for (int i = 0; i < count; i++)
        {
            Expect('$');
            int length = int.Parse(ReadLine());
            args.Add(Resp.Text(ReadExactly(length)));
            ReadExactly(2);
        }
        return args;
    }

    /// <summary>One line, without its line ending.</summary>
    public string ReadLine()
    {
        var line = new StringBuilder();
        while (true)
        {
            int b = Read();
            if (b == -1)
            {
                throw new EndOfStreamException("connection closed mid-line");
            }
            if (b == '\n')
            {
                break;
            }
            line.Append((char)b);
        }
        if (line.Length > 0 && line[line.Length - 1] == '\r')
        {
            line.Length -= 1;
        }
        return line.ToString();
    }

    /// <summary>The snapshot a master sends after FULLRESYNC: like a bulk string, minus the trailing \r\n.</summary>
    public byte[] ReadSnapshot()
    {
        Expect('$');
        return ReadExactly(int.Parse(ReadLine()));
    }

    private bool Fill()
    {
        _position = 0;
        _filled = _input.Read(_buffer, 0, _buffer.Length);
        return _filled > 0;
    }

    private int Read()
    {
        if (_position >= _filled && !Fill())
        {
            return -1;
        }
        BytesRead++;
        return _buffer[_position++];
    }

    private byte[] ReadExactly(int length)
    {
        var data = new byte[length];
        int copied = 0;
        while (copied < length)
        {
            if (_position >= _filled && !Fill())
            {
                throw new EndOfStreamException("connection closed mid-value");
            }
            int chunk = Math.Min(length - copied, _filled - _position);
            System.Array.Copy(_buffer, _position, data, copied, chunk);
            _position += chunk;
            copied += chunk;
        }
        BytesRead += length;
        return data;
    }

    private void Expect(char expected)
    {
        int b = Read();
        if (b != expected)
        {
            throw new IOException($"protocol error: expected '{expected}' but got {b}");
        }
    }
}
