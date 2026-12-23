using System.Buffers.Binary;
using System.Text;
using ICSharpCode.SharpZipLib;
using ICSharpCode.SharpZipLib.Zip.Compression;

/// <summary>
/// Unpacks a packfile into loose objects. A pack is "PACK", a version, an object
/// count, then the objects. Each one is either a whole object, or a delta: a
/// recipe for building it from another object in the pack.
/// See https://git-scm.com/docs/gitformat-pack
/// </summary>
sealed class Packfile
{
    private static readonly string?[] TypeNames = [null, "commit", "tree", "blob", "tag"];
    private const int OfsDelta = 6; // the base is given as a distance back in the pack
    private const int RefDelta = 7; // the base is given by its hash

    private record PendingDelta(int Offset, string? BaseHash, int BaseOffset, byte[] Delta);

    private readonly byte[] _pack;
    private int _position;

    private Packfile(byte[] pack) => _pack = pack;

    /// <summary>Writes every object in the pack to the repository. Returns how many there were.</summary>
    public static int UnpackInto(byte[] pack, Repository repository) => new Packfile(pack).Unpack(repository);

    private int Unpack(Repository repository)
    {
        if (_pack.Length < 12 || Encoding.ASCII.GetString(_pack, 0, 4) != "PACK")
        {
            throw new GitException("server didn't send a packfile");
        }
        int count = BinaryPrimitives.ReadInt32BigEndian(_pack.AsSpan(8, 4));
        _position = 12;

        var byOffset = new Dictionary<int, GitObject>();
        var byHash = new Dictionary<string, GitObject>();
        var pending = new List<PendingDelta>();

        for (int i = 0; i < count; i++)
        {
            int offset = _position;
            int b = NextByte();
            int type = (b >> 4) & 0x07;
            // The size is a varint whose first 4 bits share a byte with the type.
            long size = b & 0x0F;
            int shift = 4;
            while ((b & 0x80) != 0)
            {
                b = NextByte();
                size |= (long)(b & 0x7F) << shift;
                shift += 7;
            }

            switch (type)
            {
                case OfsDelta:
                {
                    int baseOffset = offset - (int)ReadOffsetDistance();
                    pending.Add(new PendingDelta(offset, null, baseOffset, Inflate((int)size)));
                    break;
                }
                case RefDelta:
                {
                    if (_position + 20 > _pack.Length)
                    {
                        throw new GitException("pack ended in the middle of an object");
                    }
                    string baseHash = Repository.Hex(_pack.AsSpan(_position, 20));
                    _position += 20;
                    pending.Add(new PendingDelta(offset, baseHash, -1, Inflate((int)size)));
                    break;
                }
                case >= 1 and <= 4:
                {
                    var obj = new GitObject(TypeNames[type]!, Inflate((int)size));
                    byOffset[offset] = obj;
                    byHash[repository.Write(obj.Type, obj.Content)] = obj;
                    break;
                }
                default:
                    throw new GitException($"unknown object type {type} in pack");
            }
        }

        // A delta's base may itself be a delta, so keep going until nothing more can be resolved.
        while (pending.Count > 0)
        {
            var stillWaiting = new List<PendingDelta>();
            foreach (PendingDelta delta in pending)
            {
                GitObject? baseObject = delta.BaseHash is string hash
                    ? byHash.GetValueOrDefault(hash) ?? repository.TryRead(hash)
                    : byOffset.GetValueOrDefault(delta.BaseOffset);
                if (baseObject is null)
                {
                    stillWaiting.Add(delta);
                    continue;
                }
                var obj = new GitObject(baseObject.Type, ApplyDelta(baseObject.Content, delta.Delta));
                byOffset[delta.Offset] = obj;
                byHash[repository.Write(obj.Type, obj.Content)] = obj;
            }
            if (stillWaiting.Count == pending.Count)
            {
                throw new GitException($"{stillWaiting.Count} delta(s) in the pack have no base object");
            }
            pending = stillWaiting;
        }
        return count;
    }

    private int NextByte()
    {
        if (_position >= _pack.Length)
        {
            throw new GitException("pack ended in the middle of an object");
        }
        return _pack[_position++];
    }

    /// <summary>
    /// The OFS_DELTA distance has its own varint flavour: each continuation adds
    /// one before shifting, so that no two encodings mean the same number.
    /// </summary>
    private long ReadOffsetDistance()
    {
        int b = NextByte();
        long distance = b & 0x7F;
        while ((b & 0x80) != 0)
        {
            b = NextByte();
            distance = ((distance + 1) << 7) | (long)(b & 0x7F);
        }
        return distance;
    }

    /// <summary>Inflates the zlib stream at the current position, and moves past exactly the bytes it used.</summary>
    private byte[] Inflate(int expectedSize)
    {
        var inflater = new Inflater(false); // false: the stream has a zlib header and adler32 trailer
        int fed = _pack.Length - _position;
        inflater.SetInput(_pack, _position, fed);
        var output = new byte[expectedSize];
        var scratch = new byte[1];
        try
        {
            int filled = 0;
            while (!inflater.IsFinished)
            {
                int produced;
                if (filled < output.Length)
                {
                    produced = inflater.Inflate(output, filled, output.Length - filled);
                    filled += produced;
                }
                else
                {
                    // The data is all here, but zlib still has its end marker to read. Let it.
                    produced = inflater.Inflate(scratch, 0, 1);
                    if (produced > 0)
                    {
                        throw new GitException("object in pack is bigger than its header says");
                    }
                }
                if (produced == 0 && !inflater.IsFinished && (inflater.IsNeedingInput || inflater.IsNeedingDictionary))
                {
                    throw new GitException("pack ended in the middle of an object");
                }
            }
            if (filled != output.Length)
            {
                throw new GitException("object in pack is smaller than its header says");
            }
            // Consumed = fed - unused (zlib header, deflate data and adler32 trailer). Doesn't rely on TotalIn's semantics.
            _position += fed - inflater.RemainingInput;
        }
        catch (SharpZipBaseException e)
        {
            throw new GitException($"corrupt object in pack: {e.Message}");
        }
        return output;
    }

    /// <summary>
    /// A delta starts with the base's size and the result's size, then a list of
    /// instructions: copy a range out of the base, or insert new bytes taken from the delta itself.
    /// </summary>
    public static byte[] ApplyDelta(byte[] baseContent, byte[] delta)
    {
        int i = 0;
        long baseSize = ReadSize(delta, ref i);
        long resultSize = ReadSize(delta, ref i);
        if (baseSize != baseContent.Length)
        {
            throw new GitException($"delta expects a base of {baseSize} bytes, got {baseContent.Length}");
        }

        var result = new MemoryStream((int)resultSize);
        while (i < delta.Length)
        {
            int instruction = delta[i++];
            if ((instruction & 0x80) != 0)
            {
                // Copy. The low 4 bits say which offset bytes follow, the next 3 which size bytes.
                int offset = 0;
                int size = 0;
                for (int bit = 0; bit < 4; bit++)
                {
                    if ((instruction & (1 << bit)) != 0)
                    {
                        offset |= delta[i++] << (8 * bit);
                    }
                }
                for (int bit = 0; bit < 3; bit++)
                {
                    if ((instruction & (1 << (4 + bit))) != 0)
                    {
                        size |= delta[i++] << (8 * bit);
                    }
                }
                if (size == 0)
                {
                    size = 0x10000; // zero means 64 KiB, the one size that doesn't fit in the bits
                }
                if (offset < 0 || (long)offset + size > baseContent.Length)
                {
                    throw new GitException("delta copies from outside its base");
                }
                result.Write(baseContent, offset, size);
            }
            else if (instruction != 0)
            {
                // Insert the next `instruction` bytes of the delta as they are.
                if (i + instruction > delta.Length)
                {
                    throw new GitException("delta insert runs past its end");
                }
                result.Write(delta, i, instruction);
                i += instruction;
            }
            else
            {
                throw new GitException("delta contains a reserved zero instruction");
            }
        }
        if (result.Length != resultSize)
        {
            throw new GitException($"delta produced {result.Length} bytes, expected {resultSize}");
        }
        return result.ToArray();
    }

    /// <summary>A plain little-endian varint, as used for the two sizes at the start of a delta.</summary>
    private static long ReadSize(byte[] data, ref int cursor)
    {
        long value = 0;
        int shift = 0;
        int b;
        do
        {
            b = data[cursor++];
            value |= (long)(b & 0x7F) << shift;
            shift += 7;
        } while ((b & 0x80) != 0);
        return value;
    }
}
