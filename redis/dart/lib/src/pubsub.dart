import 'dart:typed_data';

import 'client.dart';
import 'handler.dart';
import 'resp.dart';

class PubSub {
  final Map<String, Set<Client>> _subscribers = {};

  void register(Map<String, Handler> handlers) {
    handlers['SUBSCRIBE'] = _subscribe;
    handlers['UNSUBSCRIBE'] = _unsubscribe;
    handlers['PUBLISH'] = _publish;
  }

  /// One confirmation per channel, all sent back together.
  Uint8List _subscribe(Client client, List<String> args) {
    final channels = args.sublist(1);
    if (channels.isEmpty) {
      throw RangeError('SUBSCRIBE needs a channel');
    }
    final confirmations = <Uint8List>[];
    for (final channel in channels) {
      client.channels.add(channel);
      _subscribers.putIfAbsent(channel, () => <Client>{}).add(client);
      confirmations.add(_confirmation('subscribe', channel, client));
    }
    return Resp.concat(confirmations);
  }

  Uint8List _unsubscribe(Client client, List<String> args) {
    // With no channels named, it means every channel we're in.
    final channels = args.length > 1 ? args.sublist(1) : client.channels.toList();
    if (channels.isEmpty) {
      return Resp.array([Resp.bulk('unsubscribe'), Resp.nullBulk, Resp.integer(0)]);
    }
    final confirmations = <Uint8List>[];
    for (final channel in channels) {
      _leave(client, channel);
      confirmations.add(_confirmation('unsubscribe', channel, client));
    }
    return Resp.concat(confirmations);
  }

  Uint8List _publish(Client client, List<String> args) {
    final channel = args[1];
    final listeners = _subscribers[channel] ?? const <Client>{};
    final message = Resp.bulkArray(['message', channel, args[2]]);
    for (final listener in listeners) {
      listener.send(message);
    }
    return Resp.integer(listeners.length);
  }

  void unsubscribeAll(Client client) {
    for (final channel in client.channels.toList()) {
      _leave(client, channel);
    }
  }

  void _leave(Client client, String channel) {
    client.channels.remove(channel);
    final listeners = _subscribers[channel];
    if (listeners != null) {
      listeners.remove(client);
      if (listeners.isEmpty) {
        _subscribers.remove(channel);
      }
    }
  }

  static Uint8List _confirmation(String kind, String channel, Client client) => Resp.array(
      [Resp.bulk(kind), Resp.bulk(channel), Resp.integer(client.channels.length)]);
}
