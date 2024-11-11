<?php

declare(strict_types=1);

/**
 * Listens for DNS queries over UDP and answers them. PHP has no threads, so
 * one stream of socket_select() calls does the waiting instead: it watches the
 * listening socket and every upstream query at once. A query waiting on the
 * upstream server is parked in a PendingReply, and new requests keep being
 * answered in the meantime.
 */
final class Server
{
    /** Bigger packets are cut short, as in the Java version's 4096-byte buffer. */
    public const MAX_PACKET = 4096;

    /** Handed out when there's no upstream server, or it had nothing for us. */
    private const PLACEHOLDER_ADDRESS = "\x08\x08\x08\x08";
    private const PLACEHOLDER_TTL = 60;
    private const NOT_IMPLEMENTED = 4;
    private const FORMAT_ERROR = 1;

    /** @var array<int, array{PendingReply, int}> keyed by spl_object_id() of the upstream socket: the reply and question index it's for */
    private array $inFlight = [];

    /** @param Forwarder|null $forwarder null means answer everything ourselves */
    public function __construct(private readonly ?Forwarder $forwarder)
    {
    }

    /** @throws RuntimeException if the socket can't be set up or stops working */
    public function serve(int $port): never
    {
        $socket = @socket_create(AF_INET, SOCK_DGRAM, SOL_UDP);
        if ($socket === false) {
            throw new RuntimeException(socket_strerror(socket_last_error()));
        }
        // The tester restarts the program often, so don't trip over the previous run's socket.
        socket_set_option($socket, SOL_SOCKET, SO_REUSEADDR, 1);
        if (!@socket_bind($socket, '0.0.0.0', $port)) {
            throw new RuntimeException(socket_strerror(socket_last_error($socket)));
        }
        echo "Listening on UDP port $port\n";
        while (true) {
            $this->waitAndServe($socket);
        }
    }

    /** Waits until a request or an upstream reply comes in, or an upstream query runs out of time, and handles it. */
    private function waitAndServe(Socket $socket): void
    {
        $read = [$socket];
        $deadline = null;
        foreach ($this->inFlight as [$pending, $index]) {
            $query = $pending->waiting[$index];
            $read[] = $query->socket;
            $deadline = min($deadline ?? INF, $query->deadline);
        }
        $write = null;
        $except = null;
        $wait = $deadline === null ? null : max(0.0, $deadline - microtime(true));
        $ready = @socket_select(
            $read,
            $write,
            $except,
            $wait === null ? null : (int) $wait,
            $wait === null ? 0 : (int) ceil(fmod($wait, 1.0) * 1_000_000),
        );
        if ($ready === false) {
            throw new RuntimeException(socket_strerror(socket_last_error()));
        }

        foreach ($read as $readable) {
            if ($readable === $socket) {
                $this->receive($socket);
            } elseif (isset($this->inFlight[spl_object_id($readable)])) {
                // (Not set if an earlier failure in this round already gave up on its reply.)
                $this->collect($socket, ...$this->inFlight[spl_object_id($readable)]);
            }
        }
        $this->expire($socket);
    }

    private function receive(Socket $socket): void
    {
        $request = '';
        $ip = '';
        $port = 0;
        if (@socket_recvfrom($socket, $request, self::MAX_PACKET, 0, $ip, $port) === false) {
            throw new RuntimeException(socket_strerror(socket_last_error($socket)));
        }
        try {
            $this->answer($socket, $request, $ip, $port);
        } catch (RuntimeException | InvalidArgumentException $e) {
            self::complain($ip, $port, $e);
        }
    }

    // Requests too broken to even have an ID get no reply.
    private function answer(Socket $socket, string $request, string $ip, int $port): void
    {
        try {
            $query = Message::parse($request);
        } catch (InvalidArgumentException) {
            // We can still say "format error", as long as there's an ID to reply to.
            if (strlen($request) < 2) {
                return;
            }
            $id = unpack('n', $request)[1];
            self::send($socket, self::reply($id, 0, false, self::FORMAT_ERROR, [], []), $ip, $port);
            return;
        }

        $header = $query->header;
        if ($header->response) {
            return; // someone sent us a reply; answering it could start an endless back-and-forth
        }
        if ($header->opcode !== 0) {
            self::send($socket, self::reply($header->id, $header->opcode, $header->recursionDesired,
                self::NOT_IMPLEMENTED, $query->questions, []), $ip, $port);
            return;
        }

        $pending = new PendingReply($ip, $port, $header, $query->questions);
        if ($this->forwarder !== null) {
            // Ask about every question at once, so that several questions take no
            // longer than one. The answers still go out in question order.
            foreach ($query->questions as $index => $question) {
                try {
                    $upstream = $this->forwarder->send($question, $header->recursionDesired);
                } catch (RuntimeException | InvalidArgumentException $e) {
                    $this->abandon($pending);
                    throw new RuntimeException("couldn't resolve a question", 0, $e);
                }
                $pending->waiting[$index] = $upstream;
                $this->inFlight[spl_object_id($upstream->socket)] = [$pending, $index];
            }
        } else {
            foreach ($query->questions as $index => $question) {
                $pending->answers[$index] = self::fallback($question, null);
            }
        }
        if ($pending->waiting === []) {
            $this->deliver($socket, $pending);
        }
    }

    /** An upstream socket has a packet. If it's the reply we're after, that question is done. */
    private function collect(Socket $socket, PendingReply $pending, int $index): void
    {
        try {
            $records = $pending->waiting[$index]->receive();
        } catch (RuntimeException $e) {
            $this->abandon($pending);
            self::complain($pending->ip, $pending->port, new RuntimeException("couldn't resolve a question", 0, $e));
            return;
        }
        if ($records !== null) {
            $this->settle($socket, $pending, $index, $records);
        }
    }

    /** Upstream queries past their deadline get no more time: those questions fall back to the placeholder. */
    private function expire(Socket $socket): void
    {
        $now = microtime(true);
        foreach ($this->inFlight as [$pending, $index]) {
            if ($now >= $pending->waiting[$index]->deadline) {
                $this->settle($socket, $pending, $index, null);
            }
        }
    }

    /** @param list<ResourceRecord>|null $upstream null if the upstream server never replied */
    private function settle(Socket $socket, PendingReply $pending, int $index, ?array $upstream): void
    {
        $query = $pending->waiting[$index];
        unset($this->inFlight[spl_object_id($query->socket)], $pending->waiting[$index]);
        $query->close();
        $pending->answers[$index] = self::fallback($pending->questions[$index], $upstream);
        if ($pending->waiting === []) {
            $this->deliver($socket, $pending);
        }
    }

    /** Gives up on a reply: its remaining upstream queries are closed and forgotten. */
    private function abandon(PendingReply $pending): void
    {
        foreach ($pending->waiting as $query) {
            unset($this->inFlight[spl_object_id($query->socket)]);
            $query->close();
        }
        $pending->waiting = [];
    }

    private function deliver(Socket $socket, PendingReply $pending): void
    {
        $answers = [];
        foreach (array_keys($pending->questions) as $index) {
            array_push($answers, ...$pending->answers[$index]);
        }
        $header = $pending->header;
        try {
            self::send($socket, self::reply($header->id, 0, $header->recursionDesired, 0, $pending->questions, $answers),
                $pending->ip, $pending->port);
        } catch (RuntimeException | InvalidArgumentException $e) {
            self::complain($pending->ip, $pending->port, $e);
        }
    }

    /**
     * The upstream server's answers if it had any. Otherwise (nobody to ask, or
     * they didn't know) A questions get a fixed address.
     *
     * @param list<ResourceRecord>|null $upstream
     * @return list<ResourceRecord>
     */
    private static function fallback(Question $question, ?array $upstream): array
    {
        if ($upstream !== null && $upstream !== []) {
            return $upstream;
        }
        if ($question->type === Message::TYPE_A && $question->questionClass === Message::CLASS_IN) {
            return [new ResourceRecord($question->name, Message::TYPE_A, Message::CLASS_IN,
                self::PLACEHOLDER_TTL, self::PLACEHOLDER_ADDRESS)];
        }
        return [];
    }

    /**
     * @param list<Question> $questions
     * @param list<ResourceRecord> $answers
     */
    private static function reply(int $id, int $opcode, bool $recursionDesired, int $responseCode,
                                  array $questions, array $answers): string
    {
        $header = new Header($id, true, $opcode, false, false, $recursionDesired, false, $responseCode);
        return (new Message($header, $questions, $answers, [], []))->toBytes();
    }

    private static function send(Socket $socket, string $reply, string $ip, int $port): void
    {
        if (@socket_sendto($socket, $reply, strlen($reply), 0, $ip, $port) === false) {
            throw new RuntimeException(socket_strerror(socket_last_error($socket)));
        }
    }

    private static function complain(string $ip, int $port, Throwable $e): void
    {
        fwrite(STDERR, "Couldn't answer /$ip:$port: {$e->getMessage()}\n");
    }
}

/** A query whose reply is waiting on the upstream server. */
final class PendingReply
{
    /** @var array<int, list<ResourceRecord>> by question index, filled in as each question is settled */
    public array $answers = [];

    /** @var array<int, UpstreamQuery> by question index: the questions still waiting on upstream */
    public array $waiting = [];

    /** @param list<Question> $questions */
    public function __construct(
        public readonly string $ip,
        public readonly int $port,
        public readonly Header $header,
        public readonly array $questions,
    ) {
    }
}
