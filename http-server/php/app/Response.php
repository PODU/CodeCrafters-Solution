<?php

declare(strict_types=1);

final class Response
{
    private const REASONS = [
        200 => 'OK',
        201 => 'Created',
        400 => 'Bad Request',
        403 => 'Forbidden',
        404 => 'Not Found',
        405 => 'Method Not Allowed',
        413 => 'Content Too Large',
        431 => 'Request Header Fields Too Large',
        500 => 'Internal Server Error',
        501 => 'Not Implemented',
        505 => 'HTTP Version Not Supported',
    ];

    /** @var array<string, string> */
    private array $headers = [];
    private string $body = '';

    public function __construct(public readonly int $status)
    {
    }

    public static function text(string $text): self
    {
        return (new self(200))->body('text/plain', $text);
    }

    public function header(string $name, string $value): self
    {
        $this->headers[$name] = $value;
        return $this;
    }

    public function body(string $contentType, string $content): self
    {
        $this->headers['Content-Type'] = $contentType;
        $this->body = $content;
        return $this;
    }

    // Content-Length is added in toBytes(), so it ends up as the compressed size.
    public function gzip(): self
    {
        $compressed = gzencode($this->body);
        if ($compressed === false) {
            throw new RuntimeException('gzip failed');
        }
        $this->body = $compressed;
        $this->headers['Content-Encoding'] = 'gzip';
        return $this;
    }

    public function hasBody(): bool
    {
        return $this->body !== '';
    }

    /** A response to HEAD gets the same headers as GET would, but no body. */
    public function toBytes(bool $includeBody): string
    {
        $head = "HTTP/1.1 {$this->status} " . (self::REASONS[$this->status] ?? 'Unknown') . "\r\n";
        foreach ($this->headers as $name => $value) {
            $head .= "$name: $value\r\n";
        }
        // Content-Length is always sent, even when it's 0. Without it, a client on a
        // kept-alive connection can't tell where this response ends and the next begins.
        $head .= 'Content-Length: ' . strlen($this->body) . "\r\n\r\n";
        return $includeBody ? $head . $this->body : $head;
    }
}
