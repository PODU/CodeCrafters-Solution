using System.Globalization;
using System.Text;

/// <summary>
/// Git's pkt-line framing: four hex digits giving the length (including those
/// four digits), then the data. "0000" is a flush packet that marks the end of
/// a section, and it carries no data.
/// </summary>
sealed class PktLines(byte[] data)
{
    private int _position;

    public bool HasMore => _position + 4 <= data.Length;

    /// <summary>The next line's data, or null for a flush packet.</summary>
    public byte[]? Next()
    {
        string prefix = Encoding.ASCII.GetString(data, _position, 4);
        if (!int.TryParse(prefix, NumberStyles.AllowHexSpecifier, CultureInfo.InvariantCulture, out int length))
        {
            throw new GitException($"malformed pkt-line at byte {_position}");
        }
        if (length == 0)
        {
            _position += 4;
            return null;
        }
        if (length < 4 || _position + length > data.Length)
        {
            throw new GitException($"malformed pkt-line at byte {_position}");
        }
        byte[] line = data[(_position + 4)..(_position + length)];
        _position += length;
        return line;
    }

    /// <summary>Whatever comes after the lines read so far. The packfile, after the upload-pack NAK.</summary>
    public byte[] Rest() => data[_position..];

    public static void Write(Stream output, string line)
    {
        byte[] bytes = Encoding.UTF8.GetBytes(line);
        output.Write(Encoding.ASCII.GetBytes((bytes.Length + 4).ToString("x4")));
        output.Write(bytes);
    }

    public static void WriteFlush(Stream output) => output.Write("0000"u8);
}
