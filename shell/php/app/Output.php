<?php

declare(strict_types=1);

/** Where a builtin's text goes. */
interface Output
{
    public function write(string $text): void;
}

/** A stream such as STDOUT or an opened file, flushed on every write. */
final class StreamOutput implements Output
{
    /** @param resource $stream */
    public function __construct(private $stream)
    {
    }

    public function write(string $text): void
    {
        // A reader that has gone away makes this fail with EPIPE, which is fine.
        @fwrite($this->stream, $text);
        @fflush($this->stream);
    }
}

/** Collects text, for a builtin whose output feeds the next command. */
final class BufferOutput implements Output
{
    public string $text = '';

    public function write(string $text): void
    {
        $this->text .= $text;
    }
}
