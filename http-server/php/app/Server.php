<?php

declare(strict_types=1);

/**
 * Accepts TCP connections and serves HTTP requests on them. A single process
 * runs every connection from one stream_select() loop: sockets are
 * non-blocking, and each connection keeps its own input and output buffers.
 */
final class Server
{
    private const IDLE_TIMEOUT_SECONDS = 30.0;

    /** @var array<int, Connection> keyed by socket resource id */
    private array $connections = [];

    public function __construct(private readonly Routes $routes)
    {
    }

    public function serve(int $port): never
    {
        // The tester restarts us often; without SO_REUSEADDR the bind can fail while
        // the last run's sockets wind down. PHP sets it on Linux anyway.
        $context = stream_context_create(['socket' => ['so_reuseaddr' => true]]);
        $listener = @stream_socket_server(
            "tcp://0.0.0.0:$port",
            $errorCode,
            $errorMessage,
            STREAM_SERVER_BIND | STREAM_SERVER_LISTEN,
            $context,
        );
        if ($listener === false) {
            throw new RuntimeException($errorMessage);
        }
        stream_set_blocking($listener, false);
        echo "Listening on port $port\n";
        while (true) {
            $this->waitAndServe($listener);
        }
    }

    private function waitAndServe(mixed $listener): void
    {
        // A connection either waits for its next request or writes out a response,
        // never both. Not reading while a response is pending keeps requests in order
        // and stops a client that never reads from piling up responses.
        $read = ['listener' => $listener];
        $write = [];
        $deadline = null;
        foreach ($this->connections as $id => $connection) {
            if ($connection->wantsInput()) {
                $read[$id] = $connection->socket;
                $deadline = min($deadline ?? INF, $connection->lastActive + self::IDLE_TIMEOUT_SECONDS);
            } else {
                $write[$id] = $connection->socket;
            }
        }

        $except = null;
        $wait = $deadline === null ? null : max(0.0, $deadline - microtime(true));
        $ready = @stream_select(
            $read,
            $write,
            $except,
            $wait === null ? null : (int) $wait,
            $wait === null ? null : (int) (fmod($wait, 1.0) * 1_000_000),
        );
        if ($ready === false) {
            return; // interrupted by a signal, so just go round again
        }

        foreach ($read as $id => $socket) {
            if ($id === 'listener') {
                $this->accept($listener);
            } else {
                $this->readFrom($this->connections[$id]);
            }
        }
        foreach ($write as $id => $socket) {
            if (isset($this->connections[$id])) {
                $this->flush($this->connections[$id]);
            }
        }
        $this->closeIdle();
    }

    private function accept(mixed $listener): void
    {
        $socket = @stream_socket_accept($listener, 0);
        if ($socket === false) {
            return; // the client gave up before we got to it
        }
        stream_set_blocking($socket, false);
        $this->connections[get_resource_id($socket)] = new Connection($socket);
    }

    private function readFrom(Connection $connection): void
    {
        $data = @fread($connection->socket, 65536);
        if ($data === false) {
            $this->close($connection); // the client went away. Nothing to tell them.
            return;
        }
        if ($data === '') {
            if (!feof($connection->socket)) {
                return;
            }
            $this->process($connection, true); // the client has stopped sending
        } else {
            $connection->in .= $data;
            $connection->lastActive = microtime(true);
            if (strlen($connection->in) < $connection->needed) {
                return;
            }
            $this->process($connection, false);
        }
        $this->flush($connection);
    }

    /**
     * Answers every complete request at the front of the connection's input,
     * in order. $eof says the client has stopped sending.
     */
    private function process(Connection $connection, bool $eof): void
    {
        while (!$connection->closing) {
            try {
                $parsed = Request::parse($connection->in, $eof);
            } catch (NeedMoreData $e) {
                $connection->needed = $e->bytes;
                return;
            } catch (BadRequest $e) {
                $connection->out .= (new Response($e->status))->header('Connection', 'close')->toBytes(true);
                $connection->closing = true;
                return;
            }
            if ($parsed === null) {
                $connection->closing = true; // the client hung up
                return;
            }
            [$request, $used] = $parsed;
            $connection->in = substr($connection->in, $used);
            $connection->needed = 0;

            $keepAlive = $request->keepAlive();
            $response = $this->answer($request);
            if (!$keepAlive) {
                $response->header('Connection', 'close');
            } elseif ($request->version === 'HTTP/1.0') {
                $response->header('Connection', 'keep-alive'); // 1.0 clients need to be told it stays open
            }
            $connection->out .= $response->toBytes($request->method !== 'HEAD');
            $connection->closing = !$keepAlive;
        }
    }

    private function answer(Request $request): Response
    {
        try {
            $response = $this->routes->handle($request);
            if ($response->hasBody() && Routes::acceptsGzip($request)) {
                $response->gzip();
            }
            return $response;
        } catch (Throwable $e) {
            fwrite(STDERR, "Error handling {$request->method} {$request->target}: {$e->getMessage()}\n");
            return new Response(500);
        }
    }

    /** Writes as much pending output as the socket takes, and closes the connection once it's done. */
    private function flush(Connection $connection): void
    {
        if ($connection->out !== '') {
            $written = @fwrite($connection->socket, $connection->out);
            if ($written === false) {
                $this->close($connection); // the client went away mid-response
                return;
            }
            $connection->out = substr($connection->out, $written);
            $connection->lastActive = microtime(true);
        }
        if ($connection->closing && $connection->out === '') {
            $this->close($connection);
        }
    }

    /** Nothing came in for a while on these, so let them go. */
    private function closeIdle(): void
    {
        $now = microtime(true);
        foreach ($this->connections as $connection) {
            if ($connection->wantsInput() && $now - $connection->lastActive >= self::IDLE_TIMEOUT_SECONDS) {
                $this->close($connection);
            }
        }
    }

    private function close(Connection $connection): void
    {
        unset($this->connections[get_resource_id($connection->socket)]);
        @fclose($connection->socket);
    }
}

/** One client connection: what's been read but not yet parsed, and what's waiting to be written. */
final class Connection
{
    public string $in = '';
    public string $out = '';
    /** Don't try parsing $in again until it holds at least this many bytes. */
    public int $needed = 0;
    /** Close the connection once $out has been written. */
    public bool $closing = false;
    /** When we last read or wrote anything, for the idle timeout. */
    public float $lastActive;

    public function __construct(public readonly mixed $socket)
    {
        $this->lastActive = microtime(true);
    }

    public function wantsInput(): bool
    {
        return !$this->closing && $this->out === '';
    }
}
