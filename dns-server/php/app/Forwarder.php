<?php

declare(strict_types=1);

/**
 * Passes questions on to another DNS server. That server only answers
 * messages with a single question in them, so each question goes on its own.
 *
 * Nothing here waits. send() fires a query off and returns at once, and the
 * server's select loop hands the query its socket's packets as they arrive.
 */
final class Forwarder
{
    // Clients usually give up after about two seconds, so leave time to answer them anyway.
    private const TIMEOUT_SECONDS = 1.0;

    public function __construct(private readonly string $host, private readonly int $port)
    {
    }

    /** @throws RuntimeException if the query couldn't be sent */
    public function send(Question $question, bool $recursionDesired): UpstreamQuery
    {
        // A fresh ID for each query, so a late reply to some earlier query can't be mistaken for this one.
        $id = random_int(0, 0xFFFF);
        $bytes = (new Message(
            new Header($id, false, 0, false, false, $recursionDesired, false, 0),
            [$question], [], [], [],
        ))->toBytes();

        // Each query gets its own socket, so replies can't get mixed up between questions.
        $family = filter_var($this->host, FILTER_VALIDATE_IP, FILTER_FLAG_IPV6) !== false ? AF_INET6 : AF_INET;
        $socket = @socket_create($family, SOCK_DGRAM, SOL_UDP);
        if ($socket === false) {
            throw new RuntimeException(socket_strerror(socket_last_error()));
        }
        if (@socket_sendto($socket, $bytes, strlen($bytes), 0, $this->host, $this->port) === false) {
            $error = socket_strerror(socket_last_error($socket));
            socket_close($socket);
            throw new RuntimeException($error);
        }
        return new UpstreamQuery($socket, $id, microtime(true) + self::TIMEOUT_SECONDS);
    }
}

/** One question sent upstream, waiting for its reply until $deadline (a microtime). */
final class UpstreamQuery
{
    public function __construct(
        public readonly Socket $socket,
        private readonly int $id,
        public readonly float $deadline,
    ) {
    }

    /**
     * Reads one packet off the socket. Returns the upstream server's answers if
     * it's the reply to this query, or null if it was garbled or a stray, in
     * which case the query keeps waiting.
     *
     * @return list<ResourceRecord>|null
     * @throws RuntimeException if the socket fails
     */
    public function receive(): ?array
    {
        $packet = '';
        $from = '';
        $port = 0;
        if (@socket_recvfrom($this->socket, $packet, Server::MAX_PACKET, 0, $from, $port) === false) {
            throw new RuntimeException(socket_strerror(socket_last_error($this->socket)));
        }
        try {
            $reply = Message::parse($packet);
        } catch (InvalidArgumentException) {
            return null;
        }
        if ($reply->header->response && $reply->header->id === $this->id) {
            return $reply->answers;
        }
        return null;
    }

    public function close(): void
    {
        socket_close($this->socket);
    }
}
