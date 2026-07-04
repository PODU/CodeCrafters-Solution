<?php
// The event loop: accepts connections, reads whatever has arrived, feeds each
// connection's commands to Commands one at a time, and writes replies back as
// fast as the sockets take them. One thread, so every command is atomic.

final class Server
{
    private const READ_CHUNK = 65536;

    /** @var resource */
    private $listener;
    /** @var array<int, Client> */
    private array $clients = [];
    private ?ReplicaLink $link = null;

    public function __construct(private Config $config, private Commands $commands)
    {
    }

    /** @param resource $socket */
    public static function setNoDelay($socket): void
    {
        if (function_exists('socket_import_stream') && defined('SOL_TCP') && defined('TCP_NODELAY')) {
            $raw = @socket_import_stream($socket);
            if ($raw !== false && $raw !== null) {
                @socket_set_option($raw, SOL_TCP, TCP_NODELAY, 1);
            }
        }
    }

    public function run(): never
    {
        $port = $this->config->port();
        // The tester restarts us constantly, and SO_REUSEADDR stops "address already in use".
        $context = stream_context_create(['socket' => [
            'backlog' => 511,
            'so_reuseaddr' => true,
            'tcp_nodelay' => true,
        ]]);
        $listener = @stream_socket_server(
            "tcp://0.0.0.0:{$port}",
            $errno,
            $errstr,
            STREAM_SERVER_BIND | STREAM_SERVER_LISTEN,
            $context,
        );
        if ($listener === false) {
            fwrite(STDERR, "Couldn't listen on port {$port}: {$errstr}\n");
            exit(1);
        }
        stream_set_blocking($listener, false);
        $this->listener = $listener;

        $replicaOf = $this->config->replicaOf();
        if ($replicaOf !== null) {
            $parts = preg_split('/\s+/', trim($replicaOf));
            $this->link = new ReplicaLink($parts[0], (int) ($parts[1] ?? 6379), $port, $this->commands);
            $this->link->connect();
        }

        while (true) {
            $this->tick();
        }
    }

    private function tick(): void
    {
        $this->resumeUnblocked();

        $read = ['listener' => $this->listener];
        $write = [];
        foreach ($this->clients as $id => $client) {
            $read[$id] = $client->socket;
            if ($client->outbuf !== '') {
                $write[$id] = $client->socket;
            }
        }
        $link = $this->link;
        if ($link !== null && $link->alive) {
            $read['link'] = $link->socket;
            if ($link->master->outbuf !== '') {
                $write['link'] = $link->socket;
            }
        }
        $except = null;

        // Sleep until something arrives, or until the next blocked command times out.
        $seconds = null;
        $micros = 0;
        $deadline = $this->commands->nextDeadline();
        if ($deadline !== null) {
            $remaining = max(0, (int) ceil(($deadline - microtime(true) * 1000) * 1000));
            $seconds = intdiv($remaining, 1000000);
            $micros = $remaining % 1000000;
        }

        $ready = @stream_select($read, $write, $except, $seconds, $micros);
        if ($ready === false) {
            // Interrupted by a signal, most likely. Just go round again.
            $read = [];
            $write = [];
        }

        foreach ($write as $key => $_) {
            if ($key === 'link') {
                $link?->master?->flush();
            } elseif (isset($this->clients[$key])) {
                $this->clients[$key]->flush();
            }
        }
        foreach ($read as $key => $_) {
            if ($key === 'listener') {
                $this->accept();
            } elseif ($key === 'link') {
                if ($link !== null && $link->alive) {
                    $link->onReadable();
                }
            } elseif (isset($this->clients[$key])) {
                $this->readFrom($this->clients[$key]);
            }
        }

        $this->commands->expireBlocks();
        $this->resumeUnblocked();
    }

    private function accept(): void
    {
        while (true) {
            $socket = @stream_socket_accept($this->listener, 0);
            if ($socket === false) {
                return;
            }
            stream_set_blocking($socket, false);
            stream_set_read_buffer($socket, 0);
            stream_set_write_buffer($socket, 0);
            self::setNoDelay($socket);
            $client = new Client($socket, $this->commands->acl->passwordlessLogin());
            $this->clients[$client->id] = $client;
        }
    }

    private function readFrom(Client $client): void
    {
        $eof = false;
        while (true) {
            $data = @fread($client->socket, self::READ_CHUNK);
            if ($data === false) {
                $eof = true;
                break;
            }
            if ($data === '') {
                $eof = feof($client->socket);
                break;
            }
            $client->inbuf .= $data;
            if (strlen($data) < self::READ_CHUNK) {
                break;
            }
        }
        // Run whatever arrived before a hang-up: its effects still count.
        $this->pump($client);
        if ($eof) {
            // A client vanishing mid-command is routine. Just let it go.
            $this->close($client);
        }
    }

    /** Runs the client's complete commands, one at a time, until it runs out or gets blocked. */
    private function pump(Client $client): void
    {
        while ($client->blocked === null && !$client->closed) {
            try {
                $parsed = RespParser::parse($client->inbuf, $client->inpos);
            } catch (ProtocolError $e) {
                // Garbage on the wire. Real Redis hangs up too.
                $this->close($client);
                return;
            }
            if ($parsed === null) {
                break;
            }
            [$args, $end] = $parsed;
            $client->inpos = $end;
            if (count($args) === 0) {
                continue;
            }
            try {
                $reply = $this->commands->handle($client, $args);
            } catch (Throwable $e) {
                echo "Error running {$args[0]}: {$e}\n";
                $this->close($client);
                return;
            }
            if ($reply instanceof Block) {
                $this->commands->block($client, $reply);
            } elseif ($reply !== null) {
                $client->send($reply);
            }
            $this->commands->serveBlocked();
        }
        if ($client->inpos > 0) {
            $client->inbuf = (string) substr($client->inbuf, $client->inpos);
            $client->inpos = 0;
        }
    }

    /** Carries on with the input of clients whose blocking command just finished. */
    private function resumeUnblocked(): void
    {
        while (count($this->commands->resumable) > 0) {
            $client = array_shift($this->commands->resumable);
            if (!$client->closed && $client->socket !== null && isset($this->clients[$client->id])) {
                $this->pump($client);
            }
        }
    }

    private function close(Client $client): void
    {
        if ($client->closed) {
            return;
        }
        $client->closed = true;
        unset($this->clients[$client->id]);
        @fclose($client->socket);
        $this->commands->disconnected($client);
    }
}
