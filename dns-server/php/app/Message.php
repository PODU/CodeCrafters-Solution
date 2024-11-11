<?php

declare(strict_types=1);

/** Only the flags. The section counts come from the lists when the message is written. */
final class Header
{
    public function __construct(
        public readonly int $id,
        public readonly bool $response,
        public readonly int $opcode,
        public readonly bool $authoritative,
        public readonly bool $truncated,
        public readonly bool $recursionDesired,
        public readonly bool $recursionAvailable,
        public readonly int $responseCode,
    ) {
    }
}

final class Question
{
    public function __construct(
        public readonly string $name,
        public readonly int $type,
        public readonly int $questionClass,
    ) {
    }
}

/** A resource record. $data is kept as raw bytes: for an A record, the four bytes of the address. */
final class ResourceRecord
{
    public function __construct(
        public readonly string $name,
        public readonly int $type,
        public readonly int $recordClass,
        public readonly int $ttl,
        public readonly string $data,
    ) {
    }
}

/**
 * A DNS message: a 12-byte header, then the question, answer, authority and
 * additional sections. The wire format is in RFC 1035, section 4.1.
 */
final class Message
{
    public const TYPE_A = 1;
    public const CLASS_IN = 1;

    /**
     * @param list<Question> $questions
     * @param list<ResourceRecord> $answers
     * @param list<ResourceRecord> $authorities
     * @param list<ResourceRecord> $additionals
     */
    public function __construct(
        public readonly Header $header,
        public readonly array $questions,
        public readonly array $answers,
        public readonly array $authorities,
        public readonly array $additionals,
    ) {
    }

    /** @throws InvalidArgumentException if the packet isn't a well-formed message */
    public static function parse(string $packet): self
    {
        $in = new MessageReader($packet);
        $id = $in->u16();
        $flags = $in->u16();
        $header = new Header(
            $id,
            ($flags & 0x8000) !== 0,
            ($flags >> 11) & 0xF,
            ($flags & 0x0400) !== 0,
            ($flags & 0x0200) !== 0,
            ($flags & 0x0100) !== 0,
            ($flags & 0x0080) !== 0,
            $flags & 0xF,
        );
        $questionCount = $in->u16();
        $answerCount = $in->u16();
        $authorityCount = $in->u16();
        $additionalCount = $in->u16();

        $questions = [];
        for ($i = 0; $i < $questionCount; $i++) {
            $questions[] = new Question($in->name(), $in->u16(), $in->u16());
        }
        return new self($header, $questions, $in->records($answerCount),
            $in->records($authorityCount), $in->records($additionalCount));
    }

    // No name compression: the tester doesn't need it and answers stay small.
    public function toBytes(): string
    {
        $header = $this->header;
        $flags = ($header->response ? 0x8000 : 0)
            | ($header->opcode & 0xF) << 11
            | ($header->authoritative ? 0x0400 : 0)
            | ($header->truncated ? 0x0200 : 0)
            | ($header->recursionDesired ? 0x0100 : 0)
            | ($header->recursionAvailable ? 0x0080 : 0)
            | ($header->responseCode & 0xF);
        // pack('n') keeps the low 16 bits, like writing the two low bytes in Java.
        $out = pack('nnnnnn', $header->id, $flags, count($this->questions), count($this->answers),
            count($this->authorities), count($this->additionals));

        foreach ($this->questions as $question) {
            $out .= self::name($question->name) . pack('nn', $question->type, $question->questionClass);
        }
        foreach ([$this->answers, $this->authorities, $this->additionals] as $section) {
            foreach ($section as $record) {
                $out .= self::name($record->name)
                    . pack('nnNn', $record->type, $record->recordClass, $record->ttl, strlen($record->data))
                    . $record->data;
            }
        }
        return $out;
    }

    private static function name(string $name): string
    {
        $out = '';
        if ($name !== '') {
            $labels = explode('.', $name);
            // Trailing empty labels are dropped, as Java's String.split does.
            while ($labels !== [] && end($labels) === '') {
                array_pop($labels);
            }
            foreach ($labels as $label) {
                if ($label === '' || strlen($label) > 63) {
                    throw new InvalidArgumentException("bad label in $name");
                }
                $out .= chr(strlen($label)) . $label;
            }
        }
        return $out . "\0"; // the root: an empty label ends every name
    }
}

/** Reads a message front to back. Every read checks the bounds, so a short packet can't be misread. */
final class MessageReader
{
    private int $position = 0;
    private readonly int $length;

    public function __construct(private readonly string $packet)
    {
        $this->length = strlen($packet);
    }

    public function u8(): int
    {
        if ($this->position >= $this->length) {
            throw new InvalidArgumentException('message ends early');
        }
        return ord($this->packet[$this->position++]);
    }

    public function u16(): int
    {
        return ($this->u8() << 8) | $this->u8();
    }

    public function u32(): int
    {
        return ($this->u16() << 16) | $this->u16();
    }

    /** @return list<ResourceRecord> */
    public function records(int $count): array
    {
        $records = [];
        for ($i = 0; $i < $count; $i++) {
            $name = $this->name();
            $type = $this->u16();
            $recordClass = $this->u16();
            $ttl = $this->u32();
            $dataLength = $this->u16();
            if ($this->position + $dataLength > $this->length) {
                throw new InvalidArgumentException('record data runs past the end of the message');
            }
            $data = substr($this->packet, $this->position, $dataLength);
            $this->position += $dataLength;
            $records[] = new ResourceRecord($name, $type, $recordClass, $ttl, $data);
        }
        return $records;
    }

    /**
     * A name is a run of labels, each a length byte and that many characters,
     * ending with a zero length. To save space, a name can instead end with a
     * pointer: two bytes starting with binary 11, whose other 14 bits give
     * the offset of the rest of the name earlier in the message.
     */
    public function name(): string
    {
        $labels = [];
        $cursor = $this->position;
        $jumped = false;
        $jumps = 0;
        while (true) {
            if ($cursor >= $this->length) {
                throw new InvalidArgumentException('name runs past the end of the message');
            }
            $labelLength = ord($this->packet[$cursor]);
            if (($labelLength & 0xC0) === 0xC0) {
                if ($cursor + 1 >= $this->length) {
                    throw new InvalidArgumentException('name runs past the end of the message');
                }
                if (++$jumps > 64) {
                    throw new InvalidArgumentException('compression pointers go round in a loop');
                }
                $target = (($labelLength & 0x3F) << 8) | ord($this->packet[$cursor + 1]);
                if (!$jumped) {
                    $this->position = $cursor + 2; // reading carries on after the pointer, not after where it points
                    $jumped = true;
                }
                $cursor = $target;
                continue;
            }
            if ($labelLength === 0) {
                if (!$jumped) {
                    $this->position = $cursor + 1;
                }
                return implode('.', $labels);
            }
            if ($cursor + 1 + $labelLength > $this->length) {
                throw new InvalidArgumentException('label runs past the end of the message');
            }
            $labels[] = substr($this->packet, $cursor + 1, $labelLength);
            $cursor += 1 + $labelLength;
        }
    }
}
