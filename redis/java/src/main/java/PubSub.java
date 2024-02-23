import java.util.ArrayList;
import java.util.HashMap;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;

final class PubSub {
    private final Map<String, Set<Client>> subscribers = new HashMap<>();

    void register(Map<String, Commands.Handler> handlers) {
        handlers.put("SUBSCRIBE", this::subscribe);
        handlers.put("UNSUBSCRIBE", this::unsubscribe);
        handlers.put("PUBLISH", this::publish);
    }

    /** One confirmation per channel, all sent back together. */
    private byte[] subscribe(Client client, List<String> args) {
        List<String> channels = args.subList(1, args.size());
        if (channels.isEmpty()) {
            throw new IndexOutOfBoundsException();
        }
        List<byte[]> confirmations = new ArrayList<>();
        for (String channel : channels) {
            client.channels.add(channel);
            subscribers.computeIfAbsent(channel, c -> new LinkedHashSet<>()).add(client);
            confirmations.add(confirmation("subscribe", channel, client));
        }
        return Resp.concat(confirmations.toArray(byte[][]::new));
    }

    private byte[] unsubscribe(Client client, List<String> args) {
        // With no channels named, it means every channel we're in.
        List<String> channels = args.size() > 1 ? args.subList(1, args.size()) : new ArrayList<>(client.channels);
        if (channels.isEmpty()) {
            return Resp.array(List.of(Resp.bulk("unsubscribe"), Resp.NULL_BULK, Resp.integer(0)));
        }
        List<byte[]> confirmations = new ArrayList<>();
        for (String channel : channels) {
            leave(client, channel);
            confirmations.add(confirmation("unsubscribe", channel, client));
        }
        return Resp.concat(confirmations.toArray(byte[][]::new));
    }

    private byte[] publish(Client client, List<String> args) {
        String channel = args.get(1);
        Set<Client> listeners = subscribers.getOrDefault(channel, Set.of());
        byte[] message = Resp.bulkArray(List.of("message", channel, args.get(2)));
        for (Client listener : listeners) {
            listener.send(message);
        }
        return Resp.integer(listeners.size());
    }

    void unsubscribeAll(Client client) {
        for (String channel : new ArrayList<>(client.channels)) {
            leave(client, channel);
        }
    }

    private void leave(Client client, String channel) {
        client.channels.remove(channel);
        Set<Client> listeners = subscribers.get(channel);
        if (listeners != null) {
            listeners.remove(client);
            if (listeners.isEmpty()) {
                subscribers.remove(channel);
            }
        }
    }

    private static byte[] confirmation(String kind, String channel, Client client) {
        return Resp.array(List.of(Resp.bulk(kind), Resp.bulk(channel), Resp.integer(client.channels.size())));
    }
}
