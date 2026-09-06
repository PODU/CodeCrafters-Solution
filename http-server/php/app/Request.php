<?php

declare(strict_types=1);

/** The request was malformed. $status is the error to answer with, usually 400. */
final class BadRequest extends Exception
{
    public function __construct(public readonly int $status, string $message)
    {
        parent::__construct($message);
    }
}

/** The buffer holds only part of a request. Don't parse again until it has at least $bytes bytes. */
final class NeedMoreData extends Exception
{
    public function __construct(public readonly int $bytes)
    {
        parent::__construct();
    }
}

/** One parsed HTTP/1.x request. Header names are stored in lower case, since they're case-insensitive. */
final class Request
{
    private const MAX_LINE = 8 * 1024;
    private const MAX_HEADERS = 100;
    public const MAX_BODY = 16 * 1024 * 1024;

    /** @param array<string, string> $headers */
    public function __construct(
        public readonly string $method,
        public readonly string $target,
        public readonly string $version,
        public readonly array $headers,
        public readonly string $body,
    ) {
    }

    public function header(string $name): ?string
    {
        return $this->headers[strtolower($name)] ?? null;
    }

    /** The path part of the target, without any "?query". */
    public function path(): string
    {
        $question = strpos($this->target, '?');
        return $question === false ? $this->target : substr($this->target, 0, $question);
    }

    /**
     * Should the connection stay open after this request? HTTP/1.1 keeps it
     * open unless told "close", and HTTP/1.0 closes it unless told "keep-alive".
     */
    public function keepAlive(): bool
    {
        $tokens = strtolower($this->header('Connection') ?? '');
        if ($this->version === 'HTTP/1.0') {
            return str_contains($tokens, 'keep-alive');
        }
        return !str_contains($tokens, 'close');
    }

    /**
     * Parses the next request from the front of $buffer. Returns the request and
     * how many bytes of the buffer it used, or null if the client closed the
     * connection cleanly between requests. Throws NeedMoreData if only part of a
     * request has arrived so far; $eof says nothing more is coming.
     *
     * @return array{Request, int}|null
     */
    public static function parse(string $buffer, bool $eof): ?array
    {
        $in = new BufferReader($buffer, $eof, self::MAX_LINE);
        $requestLine = $in->line();
        // Some clients send stray blank lines between requests, and RFC 9112 says to skip them.
        while ($requestLine === '') {
            $requestLine = $in->line();
        }
        if ($requestLine === null) {
            return null;
        }

        // Like Java's split(" "), which the original used: trailing empty parts are dropped.
        $parts = explode(' ', $requestLine);
        while ($parts !== [] && end($parts) === '') {
            array_pop($parts);
        }
        if (count($parts) !== 3 || $parts[0] === '' || $parts[1] === '') {
            throw new BadRequest(400, "bad request line: $requestLine");
        }
        [$method, $target, $version] = $parts;
        if ($version !== 'HTTP/1.1' && $version !== 'HTTP/1.0') {
            throw new BadRequest(505, "unsupported version $version");
        }

        $headers = [];
        while (true) {
            $line = $in->line();
            if ($line === null) {
                throw new BadRequest(400, 'connection closed in the middle of the headers');
            }
            if ($line === '') {
                break; // a blank line ends the headers
            }
            if (count($headers) >= self::MAX_HEADERS) {
                throw new BadRequest(431, 'too many headers');
            }
            $colon = strpos($line, ':');
            if ($colon === false || $colon === 0) {
                throw new BadRequest(400, "bad header line: $line");
            }
            $name = strtolower(trim(substr($line, 0, $colon)));
            $value = trim(substr($line, $colon + 1));
            // A repeated header is the same as one header with the values joined by commas.
            $headers[$name] = isset($headers[$name]) ? $headers[$name] . ', ' . $value : $value;
        }

        $body = self::readBody($in, $headers);
        return [new self($method, $target, $version, $headers, $body), $in->position];
    }

    /** @param array<string, string> $headers */
    private static function readBody(BufferReader $in, array $headers): string
    {
        $transferEncoding = $headers['transfer-encoding'] ?? null;
        if ($transferEncoding !== null) {
            if (strcasecmp($transferEncoding, 'chunked') !== 0) {
                throw new BadRequest(501, "unsupported transfer encoding $transferEncoding");
            }
            return self::readChunked($in);
        }

        $contentLength = $headers['content-length'] ?? null;
        if ($contentLength === null) {
            return '';
        }
        // Adding 0 to a numeric string gives an int, or a float if it's too big for one.
        $length = preg_match('/^[+-]?[0-9]+$/D', $contentLength) ? $contentLength + 0 : null;
        if (!is_int($length) || $length < 0) {
            throw new BadRequest(400, "bad Content-Length: $contentLength");
        }
        if ($length > self::MAX_BODY) {
            throw new BadRequest(413, 'body too big');
        }
        return $in->bytes($length, 'connection closed before the whole body arrived');
    }

    /** Chunked bodies are a series of "<size in hex>\r\n<data>\r\n", ending with a chunk of size 0. */
    private static function readChunked(BufferReader $in): string
    {
        $body = '';
        while (true) {
            $sizeLine = $in->line();
            if ($sizeLine === null) {
                throw new BadRequest(400, 'connection closed in the middle of a chunked body');
            }
            $semicolon = strpos($sizeLine, ';'); // chunk extensions can follow the size; they're ignored
            $size = self::parseChunkSize(trim($semicolon === false ? $sizeLine : substr($sizeLine, 0, $semicolon)));
            if ($size === null) {
                throw new BadRequest(400, "bad chunk size: $sizeLine");
            }
            if ($size < 0 || strlen($body) + $size > self::MAX_BODY) {
                throw new BadRequest(413, 'body too big');
            }
            if ($size === 0) {
                // Optional trailer headers follow the last chunk, up to a blank line.
                do {
                    $trailer = $in->line();
                } while ($trailer !== null && $trailer !== '');
                return $body;
            }
            $body .= $in->bytes($size, 'connection closed in the middle of a chunk');
            $in->line(); // the CRLF after each chunk's data
        }
    }

    /**
     * Reads a chunk size the way the Java original's Integer.parseInt(hex, 16)
     * did: an optional sign, hex digits, and it must fit in 32 bits.
     */
    private static function parseChunkSize(string $hex): ?int
    {
        if (!preg_match('/^([+-]?)([0-9a-fA-F]+)$/D', $hex, $match)) {
            return null;
        }
        $digits = ltrim($match[2], '0');
        if (strlen($digits) > 8) {
            return null;
        }
        $size = $match[1] === '-' ? -hexdec($digits) : hexdec($digits);
        return $size >= -0x80000000 && $size <= 0x7FFFFFFF ? $size : null;
    }
}

/**
 * Reads lines and runs of bytes from the front of a buffer that may not hold
 * the whole request yet. Running out of data throws NeedMoreData, unless
 * $eof says no more is coming.
 */
final class BufferReader
{
    public int $position = 0;

    public function __construct(
        private readonly string $buffer,
        private readonly bool $eof,
        private readonly int $maxLine,
    ) {
    }

    /**
     * Reads one line, without its line ending. Lines should end in CRLF, but a bare
     * LF is accepted too. Returns null at the end of the stream if nothing was read.
     */
    public function line(): ?string
    {
        $newline = strpos($this->buffer, "\n", $this->position);
        $end = $newline === false ? strlen($this->buffer) : $newline;
        if ($end - $this->position > $this->maxLine) {
            throw new BadRequest(431, 'line too long');
        }
        if ($newline === false) {
            if (!$this->eof) {
                throw new NeedMoreData(strlen($this->buffer) + 1);
            }
            if ($this->position === strlen($this->buffer)) {
                return null;
            }
            throw new BadRequest(400, 'connection closed in the middle of a line');
        }
        $line = substr($this->buffer, $this->position, $newline - $this->position);
        $this->position = $newline + 1;
        return str_ends_with($line, "\r") ? substr($line, 0, -1) : $line;
    }

    /** Reads exactly $count bytes. $cutShort is the error message if the stream ends first. */
    public function bytes(int $count, string $cutShort): string
    {
        if (strlen($this->buffer) - $this->position < $count) {
            if (!$this->eof) {
                throw new NeedMoreData($this->position + $count);
            }
            throw new BadRequest(400, $cutShort);
        }
        $bytes = substr($this->buffer, $this->position, $count);
        $this->position += $count;
        return $bytes;
    }
}
