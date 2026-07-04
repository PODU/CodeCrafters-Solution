<?php
// Pub/sub: SUBSCRIBE, UNSUBSCRIBE and PUBLISH.

final class PubSub
{
    /** @var array<string, array<int, Client>> channel => client id => client */
    private array $subscribers = [];

    public function register(array &$handlers): void
    {
        $handlers['SUBSCRIBE'] = $this->subscribe(...);
        $handlers['UNSUBSCRIBE'] = $this->unsubscribe(...);
        $handlers['PUBLISH'] = $this->publish(...);
    }

    /** One confirmation per channel, all sent back together. */
    private function subscribe(Client $client, array $args): string
    {
        $channels = array_slice($args, 1);
        if (count($channels) === 0) {
            throw new WrongArgs();
        }
        $confirmations = '';
        foreach ($channels as $channel) {
            $client->channels[$channel] = true;
            $this->subscribers[$channel][$client->id] = $client;
            $confirmations .= self::confirmation('subscribe', $channel, $client);
        }
        return $confirmations;
    }

    private function unsubscribe(Client $client, array $args): string
    {
        // With no channels named, it means every channel we're in.
        $channels = count($args) > 1 ? array_slice($args, 1) : self::channelsOf($client);
        if (count($channels) === 0) {
            return Resp::arrayOf([Resp::bulk('unsubscribe'), Resp::NULL_BULK, Resp::integer(0)]);
        }
        $confirmations = '';
        foreach ($channels as $channel) {
            $this->leave($client, $channel);
            $confirmations .= self::confirmation('unsubscribe', $channel, $client);
        }
        return $confirmations;
    }

    private function publish(Client $client, array $args): string
    {
        $channel = Args::get($args, 1);
        $listeners = $this->subscribers[$channel] ?? [];
        $message = Resp::bulkArray(['message', $channel, Args::get($args, 2)]);
        foreach ($listeners as $listener) {
            $listener->send($message);
        }
        return Resp::integer(count($listeners));
    }

    public function unsubscribeAll(Client $client): void
    {
        foreach (self::channelsOf($client) as $channel) {
            $this->leave($client, $channel);
        }
    }

    /** @return string[] */
    private static function channelsOf(Client $client): array
    {
        return array_map('strval', array_keys($client->channels));
    }

    private function leave(Client $client, string $channel): void
    {
        unset($client->channels[$channel]);
        if (isset($this->subscribers[$channel])) {
            unset($this->subscribers[$channel][$client->id]);
            if (count($this->subscribers[$channel]) === 0) {
                unset($this->subscribers[$channel]);
            }
        }
    }

    private static function confirmation(string $kind, string $channel, Client $client): string
    {
        return Resp::arrayOf([Resp::bulk($kind), Resp::bulk($channel), Resp::integer(count($client->channels))]);
    }
}
