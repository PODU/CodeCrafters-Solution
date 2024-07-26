import java.io.ByteArrayOutputStream;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.List;

/**
 * A DNS message: a 12-byte header, then the question, answer, authority and
 * additional sections. The wire format is in RFC 1035, section 4.1.
 */
record Message(Header header, List<Question> questions, List<ResourceRecord> answers,
               List<ResourceRecord> authorities, List<ResourceRecord> additionals) {

    static final int TYPE_A = 1;
    static final int CLASS_IN = 1;

    /** Only the flags. The section counts come from the lists when the message is written. */
    record Header(int id, boolean response, int opcode, boolean authoritative, boolean truncated,
                  boolean recursionDesired, boolean recursionAvailable, int responseCode) { }

    record Question(String name, int type, int questionClass) { }

    /** A resource record. data is kept as raw bytes: for an A record, the four bytes of the address. */
    record ResourceRecord(String name, int type, int recordClass, long ttl, byte[] data) { }

    static Message parse(byte[] packet, int length) {
        Reader in = new Reader(packet, length);
        int id = in.u16();
        int flags = in.u16();
        Header header = new Header(
                id,
                (flags & 0x8000) != 0,
                (flags >> 11) & 0xF,
                (flags & 0x0400) != 0,
                (flags & 0x0200) != 0,
                (flags & 0x0100) != 0,
                (flags & 0x0080) != 0,
                flags & 0xF);
        int questionCount = in.u16();
        int answerCount = in.u16();
        int authorityCount = in.u16();
        int additionalCount = in.u16();

        List<Question> questions = new ArrayList<>();
        for (int i = 0; i < questionCount; i++) {
            questions.add(new Question(in.name(), in.u16(), in.u16()));
        }
        return new Message(header, questions, in.records(answerCount),
                in.records(authorityCount), in.records(additionalCount));
    }

    private static final class Reader {
        private final byte[] packet;
        private final int length;
        private int position;

        Reader(byte[] packet, int length) {
            this.packet = packet;
            this.length = length;
        }

        int u8() {
            if (position >= length) {
                throw new IllegalArgumentException("message ends early");
            }
            return packet[position++] & 0xFF;
        }

        int u16() {
            return (u8() << 8) | u8();
        }

        long u32() {
            return ((long) u16() << 16) | u16();
        }

        List<ResourceRecord> records(int count) {
            List<ResourceRecord> records = new ArrayList<>();
            for (int i = 0; i < count; i++) {
                String name = name();
                int type = u16();
                int recordClass = u16();
                long ttl = u32();
                int dataLength = u16();
                if (position + dataLength > length) {
                    throw new IllegalArgumentException("record data runs past the end of the message");
                }
                byte[] data = new byte[dataLength];
                System.arraycopy(packet, position, data, 0, dataLength);
                position += dataLength;
                records.add(new ResourceRecord(name, type, recordClass, ttl, data));
            }
            return records;
        }

        /**
         * A name is a run of labels, each a length byte and that many characters,
         * ending with a zero length. To save space, a name can instead end with a
         * pointer: two bytes starting with binary 11, whose other 14 bits give
         * the offset of the rest of the name earlier in the message.
         */
        String name() {
            StringBuilder name = new StringBuilder();
            int cursor = position;
            boolean jumped = false;
            int jumps = 0;
            while (true) {
                if (cursor >= length) {
                    throw new IllegalArgumentException("name runs past the end of the message");
                }
                int labelLength = packet[cursor] & 0xFF;
                if ((labelLength & 0xC0) == 0xC0) {
                    if (cursor + 1 >= length) {
                        throw new IllegalArgumentException("name runs past the end of the message");
                    }
                    if (++jumps > 64) {
                        throw new IllegalArgumentException("compression pointers go round in a loop");
                    }
                    int target = ((labelLength & 0x3F) << 8) | (packet[cursor + 1] & 0xFF);
                    if (!jumped) {
                        position = cursor + 2; // reading carries on after the pointer, not after where it points
                        jumped = true;
                    }
                    cursor = target;
                    continue;
                }
                if (labelLength == 0) {
                    if (!jumped) {
                        position = cursor + 1;
                    }
                    return name.toString();
                }
                if (cursor + 1 + labelLength > length) {
                    throw new IllegalArgumentException("label runs past the end of the message");
                }
                if (!name.isEmpty()) {
                    name.append('.');
                }
                name.append(new String(packet, cursor + 1, labelLength, StandardCharsets.ISO_8859_1));
                cursor += 1 + labelLength;
            }
        }
    }

    /** Writes the message out without compressing names. The tester doesn't need it, and the answers stay small. */
    byte[] toBytes() {
        ByteArrayOutputStream out = new ByteArrayOutputStream(512);
        u16(out, header.id());
        int flags = (header.response() ? 0x8000 : 0)
                | (header.opcode() & 0xF) << 11
                | (header.authoritative() ? 0x0400 : 0)
                | (header.truncated() ? 0x0200 : 0)
                | (header.recursionDesired() ? 0x0100 : 0)
                | (header.recursionAvailable() ? 0x0080 : 0)
                | (header.responseCode() & 0xF);
        u16(out, flags);
        u16(out, questions.size());
        u16(out, answers.size());
        u16(out, authorities.size());
        u16(out, additionals.size());

        for (Question question : questions) {
            name(out, question.name());
            u16(out, question.type());
            u16(out, question.questionClass());
        }
        for (List<ResourceRecord> section : List.of(answers, authorities, additionals)) {
            for (ResourceRecord record : section) {
                name(out, record.name());
                u16(out, record.type());
                u16(out, record.recordClass());
                u16(out, (int) (record.ttl() >>> 16));
                u16(out, (int) record.ttl());
                u16(out, record.data().length);
                out.writeBytes(record.data());
            }
        }
        return out.toByteArray();
    }

    private static void u16(ByteArrayOutputStream out, int value) {
        out.write(value >> 8);
        out.write(value);
    }

    private static void name(ByteArrayOutputStream out, String name) {
        if (!name.isEmpty()) {
            for (String label : name.split("\\.")) {
                byte[] bytes = label.getBytes(StandardCharsets.ISO_8859_1);
                if (bytes.length == 0 || bytes.length > 63) {
                    throw new IllegalArgumentException("bad label in " + name);
                }
                out.write(bytes.length);
                out.writeBytes(bytes);
            }
        }
        out.write(0); // the root: an empty label ends every name
    }
}
