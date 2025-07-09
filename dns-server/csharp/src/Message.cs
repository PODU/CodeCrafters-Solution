using System.Text;

/// <summary>Only the flags. The section counts come from the lists when the message is written.</summary>
internal sealed record Header(int Id, bool Response, int Opcode, bool Authoritative, bool Truncated,
                              bool RecursionDesired, bool RecursionAvailable, int ResponseCode);

internal sealed record Question(string Name, int Type, int QuestionClass);

/// <summary>A resource record. Data is kept as raw bytes: for an A record, the four bytes of the address.</summary>
internal sealed record ResourceRecord(string Name, int Type, int RecordClass, long Ttl, byte[] Data);

/// <summary>
/// A DNS message: a 12-byte header, then the question, answer, authority and
/// additional sections. The wire format is in RFC 1035, section 4.1.
/// </summary>
internal sealed record Message(Header Header, IReadOnlyList<Question> Questions, IReadOnlyList<ResourceRecord> Answers,
                               IReadOnlyList<ResourceRecord> Authorities, IReadOnlyList<ResourceRecord> Additionals)
{
    public const int TypeA = 1;
    public const int ClassIn = 1;

    public sealed class MalformedException(string message) : Exception(message);

    public static Message Parse(byte[] packet, int length)
    {
        var input = new Reader(packet, length);
        int id = input.U16();
        int flags = input.U16();
        var header = new Header(
            id,
            (flags & 0x8000) != 0,
            (flags >> 11) & 0xF,
            (flags & 0x0400) != 0,
            (flags & 0x0200) != 0,
            (flags & 0x0100) != 0,
            (flags & 0x0080) != 0,
            flags & 0xF);
        int questionCount = input.U16();
        int answerCount = input.U16();
        int authorityCount = input.U16();
        int additionalCount = input.U16();

        var questions = new List<Question>();
        for (int i = 0; i < questionCount; i++)
        {
            questions.Add(new Question(input.Name(), input.U16(), input.U16()));
        }
        return new Message(header, questions, input.Records(answerCount),
            input.Records(authorityCount), input.Records(additionalCount));
    }

    private sealed class Reader(byte[] packet, int length)
    {
        private int position;

        public int U8()
        {
            if (position >= length)
            {
                throw new MalformedException("message ends early");
            }
            return packet[position++];
        }

        public int U16()
        {
            return (U8() << 8) | U8();
        }

        public long U32()
        {
            return ((long)U16() << 16) | (long)U16();
        }

        public List<ResourceRecord> Records(int count)
        {
            var records = new List<ResourceRecord>();
            for (int i = 0; i < count; i++)
            {
                string name = Name();
                int type = U16();
                int recordClass = U16();
                long ttl = U32();
                int dataLength = U16();
                if (position + dataLength > length)
                {
                    throw new MalformedException("record data runs past the end of the message");
                }
                byte[] data = packet.AsSpan(position, dataLength).ToArray();
                position += dataLength;
                records.Add(new ResourceRecord(name, type, recordClass, ttl, data));
            }
            return records;
        }

        /// <summary>
        /// A name is a run of labels, each a length byte and that many characters,
        /// ending with a zero length. To save space, a name can instead end with a
        /// pointer: two bytes starting with binary 11, whose other 14 bits give
        /// the offset of the rest of the name earlier in the message.
        /// </summary>
        public string Name()
        {
            var name = new StringBuilder();
            int cursor = position;
            bool jumped = false;
            int jumps = 0;
            while (true)
            {
                if (cursor >= length)
                {
                    throw new MalformedException("name runs past the end of the message");
                }
                int labelLength = packet[cursor];
                if ((labelLength & 0xC0) == 0xC0)
                {
                    if (cursor + 1 >= length)
                    {
                        throw new MalformedException("name runs past the end of the message");
                    }
                    if (++jumps > 64)
                    {
                        throw new MalformedException("compression pointers go round in a loop");
                    }
                    int target = ((labelLength & 0x3F) << 8) | packet[cursor + 1];
                    if (!jumped)
                    {
                        position = cursor + 2; // reading carries on after the pointer, not after where it points
                        jumped = true;
                    }
                    cursor = target;
                    continue;
                }
                if (labelLength == 0)
                {
                    if (!jumped)
                    {
                        position = cursor + 1;
                    }
                    return name.ToString();
                }
                if (cursor + 1 + labelLength > length)
                {
                    throw new MalformedException("label runs past the end of the message");
                }
                if (name.Length > 0)
                {
                    name.Append('.');
                }
                name.Append(Encoding.Latin1.GetString(packet, cursor + 1, labelLength));
                cursor += 1 + labelLength;
            }
        }
    }

    /// <summary>Writes the message out without compressing names. The tester doesn't need it, and the answers stay small.</summary>
    public byte[] ToBytes()
    {
        var output = new MemoryStream(512);
        U16(output, Header.Id);
        int flags = (Header.Response ? 0x8000 : 0)
                    | (Header.Opcode & 0xF) << 11
                    | (Header.Authoritative ? 0x0400 : 0)
                    | (Header.Truncated ? 0x0200 : 0)
                    | (Header.RecursionDesired ? 0x0100 : 0)
                    | (Header.RecursionAvailable ? 0x0080 : 0)
                    | (Header.ResponseCode & 0xF);
        U16(output, flags);
        U16(output, Questions.Count);
        U16(output, Answers.Count);
        U16(output, Authorities.Count);
        U16(output, Additionals.Count);

        foreach (Question question in Questions)
        {
            WriteName(output, question.Name);
            U16(output, question.Type);
            U16(output, question.QuestionClass);
        }
        foreach (IReadOnlyList<ResourceRecord> section in new[] { Answers, Authorities, Additionals })
        {
            foreach (ResourceRecord record in section)
            {
                WriteName(output, record.Name);
                U16(output, record.Type);
                U16(output, record.RecordClass);
                U16(output, (int)(record.Ttl >>> 16));
                U16(output, (int)record.Ttl);
                U16(output, record.Data.Length);
                output.Write(record.Data);
            }
        }
        return output.ToArray();
    }

    private static void U16(MemoryStream output, int value)
    {
        output.WriteByte((byte)(value >> 8));
        output.WriteByte((byte)value);
    }

    private static void WriteName(MemoryStream output, string name)
    {
        if (name.Length > 0)
        {
            // Split the way Java's String.split does, which drops trailing empty parts: "a." is just "a".
            string[] labels = name.Split('.');
            int count = labels.Length;
            while (count > 0 && labels[count - 1].Length == 0)
            {
                count--;
            }
            for (int i = 0; i < count; i++)
            {
                byte[] bytes = Encoding.Latin1.GetBytes(labels[i]);
                if (bytes.Length == 0 || bytes.Length > 63)
                {
                    throw new ArgumentException("bad label in " + name);
                }
                output.WriteByte((byte)bytes.Length);
                output.Write(bytes);
            }
        }
        output.WriteByte(0); // the root: an empty label ends every name
    }
}
