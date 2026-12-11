# frozen_string_literal: true

# A DNS message: a 12-byte header, then the question, answer, authority and
# additional sections. The wire format is in RFC 1035, section 4.1.
Message = Data.define(:header, :questions, :answers, :authorities, :additionals)

class Message
  TYPE_A = 1
  CLASS_IN = 1

  # The message couldn't be read, or a name in it couldn't be written.
  class FormatError < StandardError; end

  # Only the flags. The section counts come from the lists when the message is written.
  Header = Data.define(:id, :response, :opcode, :authoritative, :truncated,
                       :recursion_desired, :recursion_available, :response_code)

  Question = Data.define(:name, :type, :question_class)

  # A resource record. data is kept as a binary string: for an A record, the four bytes of the address.
  ResourceRecord = Data.define(:name, :type, :record_class, :ttl, :data)

  def self.parse(packet)
    reader = Reader.new(packet)
    id = reader.u16
    flags = reader.u16
    header = Header.new(
      id:,
      response: flags.anybits?(0x8000),
      opcode: (flags >> 11) & 0xF,
      authoritative: flags.anybits?(0x0400),
      truncated: flags.anybits?(0x0200),
      recursion_desired: flags.anybits?(0x0100),
      recursion_available: flags.anybits?(0x0080),
      response_code: flags & 0xF
    )
    question_count = reader.u16
    answer_count = reader.u16
    authority_count = reader.u16
    additional_count = reader.u16

    questions = Array.new(question_count) { Question.new(reader.name, reader.u16, reader.u16) }
    new(header, questions, reader.records(answer_count),
        reader.records(authority_count), reader.records(additional_count))
  end

  # Reads a packet front to back. Names are kept as binary strings, one character per byte.
  class Reader
    def initialize(packet)
      @packet = packet
      @position = 0
    end

    def u8
      raise FormatError, "message ends early" if @position >= @packet.bytesize

      byte = @packet.getbyte(@position)
      @position += 1
      byte
    end

    def u16 = (u8 << 8) | u8

    def u32 = (u16 << 16) | u16

    def records(count)
      Array.new(count) do
        record_name = name
        type = u16
        record_class = u16
        ttl = u32
        data_length = u16
        if @position + data_length > @packet.bytesize
          raise FormatError, "record data runs past the end of the message"
        end

        data = @packet.byteslice(@position, data_length)
        @position += data_length
        ResourceRecord.new(record_name, type, record_class, ttl, data)
      end
    end

    # A name is a run of labels, each a length byte and that many characters,
    # ending with a zero length. To save space, a name can instead end with a
    # pointer: two bytes starting with binary 11, whose other 14 bits give
    # the offset of the rest of the name earlier in the message.
    def name
      labels = []
      cursor = @position
      jumped = false
      jumps = 0
      loop do
        raise FormatError, "name runs past the end of the message" if cursor >= @packet.bytesize

        label_length = @packet.getbyte(cursor)
        if label_length.allbits?(0xC0)
          raise FormatError, "name runs past the end of the message" if cursor + 1 >= @packet.bytesize

          jumps += 1
          raise FormatError, "compression pointers go round in a loop" if jumps > 64

          target = ((label_length & 0x3F) << 8) | @packet.getbyte(cursor + 1)
          unless jumped
            @position = cursor + 2 # reading carries on after the pointer, not after where it points
            jumped = true
          end
          cursor = target
          next
        end
        if label_length.zero?
          @position = cursor + 1 unless jumped
          return labels.join(".")
        end
        if cursor + 1 + label_length > @packet.bytesize
          raise FormatError, "label runs past the end of the message"
        end

        labels << @packet.byteslice(cursor + 1, label_length)
        cursor += 1 + label_length
      end
    end
  end
  private_constant :Reader

  # Writes the message out without compressing names. The tester doesn't need it, and the answers stay small.
  def to_bytes
    flags = (header.response ? 0x8000 : 0) |
            ((header.opcode & 0xF) << 11) |
            (header.authoritative ? 0x0400 : 0) |
            (header.truncated ? 0x0200 : 0) |
            (header.recursion_desired ? 0x0100 : 0) |
            (header.recursion_available ? 0x0080 : 0) |
            (header.response_code & 0xF)
    out = [header.id, flags, questions.size, answers.size, authorities.size, additionals.size].pack("n6")

    questions.each do |question|
      write_name(out, question.name)
      out << [question.type, question.question_class].pack("n2")
    end
    [answers, authorities, additionals].each do |section|
      section.each do |record|
        write_name(out, record.name)
        out << [record.type, record.record_class, record.ttl, record.data.bytesize].pack("nnNn")
        out << record.data
      end
    end
    out
  end

  private

  def write_name(out, name)
    # split drops empty labels at the end (so "a." is written as "a"), but keeps them anywhere else.
    name.split(".").each do |label|
      raise FormatError, "bad label in #{name}" if label.empty? || label.bytesize > 63

      out << [label.bytesize, label].pack("Ca*")
    end
    out << "\0" # the root: an empty label ends every name
  end
end
