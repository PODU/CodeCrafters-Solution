defmodule Message do
  @moduledoc """
  A DNS message: a 12-byte header, then the question, answer, authority and
  additional sections. The wire format is in RFC 1035, section 4.1.

  Names are kept as raw binaries, one byte per character, with the labels
  joined by dots.
  """

  defmodule Header do
    @moduledoc "Only the flags. The section counts come from the lists when the message is written."
    defstruct id: 0,
              response: false,
              opcode: 0,
              authoritative: false,
              truncated: false,
              recursion_desired: false,
              recursion_available: false,
              response_code: 0
  end

  defmodule Question do
    @moduledoc false
    defstruct [:name, :type, :class]
  end

  defmodule ResourceRecord do
    @moduledoc "A resource record. data is kept as raw bytes: for an A record, the four bytes of the address."
    defstruct [:name, :type, :class, :ttl, :data]
  end

  defmodule Malformed do
    @moduledoc "The message couldn't be parsed."
    defexception [:message]
  end

  defstruct header: struct(Header), questions: [], answers: [], authorities: [], additionals: []

  @doc "Parses a whole message. Returns `{:ok, message}`, or `{:error, reason}` if it's malformed."
  def parse(packet) do
    {header, {question_count, answer_count, authority_count, additional_count}} =
      read_header(packet)

    {questions, offset} = read_many(packet, 12, question_count, &read_question/2)
    {answers, offset} = read_many(packet, offset, answer_count, &read_record/2)
    {authorities, offset} = read_many(packet, offset, authority_count, &read_record/2)
    {additionals, _offset} = read_many(packet, offset, additional_count, &read_record/2)

    {:ok,
     %Message{
       header: header,
       questions: questions,
       answers: answers,
       authorities: authorities,
       additionals: additionals
     }}
  rescue
    e in Malformed -> {:error, e.message}
  end

  defp read_header(
         <<id::16, response::1, opcode::4, authoritative::1, truncated::1, recursion_desired::1,
           recursion_available::1, _reserved::3, response_code::4, question_count::16,
           answer_count::16, authority_count::16, additional_count::16, _::binary>>
       ) do
    header = %Header{
      id: id,
      response: response == 1,
      opcode: opcode,
      authoritative: authoritative == 1,
      truncated: truncated == 1,
      recursion_desired: recursion_desired == 1,
      recursion_available: recursion_available == 1,
      response_code: response_code
    }

    {header, {question_count, answer_count, authority_count, additional_count}}
  end

  defp read_header(_), do: raise(Malformed, "message ends early")

  # Reads count items one after another, starting at offset. Returns them and
  # the offset just past the last one.
  defp read_many(packet, offset, count, read) do
    Enum.map_reduce(1..count//1, offset, fn _, offset -> read.(packet, offset) end)
  end

  defp read_question(packet, offset) do
    {name, offset} = read_name(packet, offset)

    case packet do
      <<_::binary-size(offset), type::16, class::16, _::binary>> ->
        {%Question{name: name, type: type, class: class}, offset + 4}

      _ ->
        raise Malformed, "message ends early"
    end
  end

  defp read_record(packet, offset) do
    {name, offset} = read_name(packet, offset)

    case packet do
      <<_::binary-size(offset), type::16, class::16, ttl::32, data_length::16,
        data::binary-size(data_length), _::binary>> ->
        record = %ResourceRecord{name: name, type: type, class: class, ttl: ttl, data: data}
        {record, offset + 10 + data_length}

      <<_::binary-size(offset), _fixed_fields::binary-size(10), _::binary>> ->
        raise Malformed, "record data runs past the end of the message"

      _ ->
        raise Malformed, "message ends early"
    end
  end

  # A name is a run of labels, each a length byte and that many characters,
  # ending with a zero length. To save space, a name can instead end with a
  # pointer: two bytes starting with binary 11, whose other 14 bits give the
  # offset of the rest of the name earlier in the message.
  defp read_name(packet, offset), do: read_labels(packet, offset, [], nil, 0)

  # cursor is where the next label is. resume is where reading carries on once
  # the name is done: after the first pointer, not after where it points. It
  # stays nil until a pointer is followed.
  defp read_labels(packet, cursor, labels, resume, jumps) do
    case packet do
      <<_::binary-size(cursor), 0b11::2, _target::14, _::binary>> when jumps == 64 ->
        raise Malformed, "compression pointers go round in a loop"

      <<_::binary-size(cursor), 0b11::2, target::14, _::binary>> ->
        read_labels(packet, target, labels, resume || cursor + 2, jumps + 1)

      <<_::binary-size(cursor), 0, _::binary>> ->
        name = labels |> Enum.reverse() |> Enum.join(".")
        {name, resume || cursor + 1}

      <<_::binary-size(cursor), label_length, label::binary-size(label_length), _::binary>> ->
        read_labels(packet, cursor + 1 + label_length, [label | labels], resume, jumps)

      <<_::binary-size(cursor), _label_length, _::binary>> ->
        raise Malformed, "label runs past the end of the message"

      _ ->
        raise Malformed, "name runs past the end of the message"
    end
  end

  @doc """
  Writes the message out without compressing names. The tester doesn't need
  it, and the answers stay small.
  """
  def encode(%Message{header: header} = message) do
    records = message.answers ++ message.authorities ++ message.additionals

    IO.iodata_to_binary([
      <<header.id::16, bit(header.response)::1, header.opcode::4, bit(header.authoritative)::1,
        bit(header.truncated)::1, bit(header.recursion_desired)::1,
        bit(header.recursion_available)::1, 0::3, header.response_code::4>>,
      <<length(message.questions)::16, length(message.answers)::16,
        length(message.authorities)::16, length(message.additionals)::16>>,
      Enum.map(message.questions, &encode_question/1),
      Enum.map(records, &encode_record/1)
    ])
  end

  defp bit(true), do: 1
  defp bit(false), do: 0

  defp encode_question(%Question{name: name, type: type, class: class}) do
    [encode_name(name), <<type::16, class::16>>]
  end

  defp encode_record(%ResourceRecord{name: name, type: type, class: class, ttl: ttl, data: data}) do
    [encode_name(name), <<type::16, class::16, ttl::32, byte_size(data)::16>>, data]
  end

  # Empty labels at the end are dropped, so a name ending in a dot still ends
  # cleanly at the root. Anywhere else, an empty or overlong label is an error.
  defp encode_name(""), do: <<0>>

  defp encode_name(name) do
    labels =
      name
      |> :binary.split(".", [:global])
      |> Enum.reverse()
      |> Enum.drop_while(&(&1 == ""))
      |> Enum.reverse()

    # The root: an empty label ends every name.
    [Enum.map(labels, &encode_label(&1, name)), 0]
  end

  defp encode_label(label, _name) when byte_size(label) in 1..63,
    do: [byte_size(label), label]

  defp encode_label(_label, name), do: raise(ArgumentError, "bad label in #{name}")
end
