<?php
// Commands about the server itself rather than any data.

final class ServerCommands
{
    public function __construct(private Config $config, private Replication $replication)
    {
    }

    public function register(array &$handlers): void
    {
        $handlers['PING'] = $this->ping(...);
        $handlers['ECHO'] = fn (Client $client, array $args): string => Resp::bulk(Args::get($args, 1));
        $handlers['CONFIG'] = $this->configCommand(...);
        $handlers['INFO'] = fn (Client $client, array $args): string => Resp::bulk($this->replication->info());
        // redis-cli asks for command docs when it connects. An empty answer keeps it happy.
        $handlers['COMMAND'] = fn (Client $client, array $args): string => Resp::EMPTY_ARRAY;
    }

    private function ping(Client $client, array $args): string
    {
        if ($client->isSubscribed()) {
            return Resp::bulkArray(['pong', count($args) > 1 ? $args[1] : '']);
        }
        return count($args) > 1 ? Resp::bulk($args[1]) : Resp::simple('PONG');
    }

    private function configCommand(Client $client, array $args): string
    {
        $sub = Args::get($args, 1);
        if (strcasecmp($sub, 'GET') !== 0) {
            throw new CommandError("ERR CONFIG subcommand '{$sub}' isn't supported");
        }
        $pairs = [];
        foreach (array_slice($args, 2) as $name) {
            $value = $this->config->get($name);
            if ($value !== null) {
                $pairs[] = $name;
                $pairs[] = $value;
            }
        }
        return Resp::bulkArray($pairs);
    }
}
