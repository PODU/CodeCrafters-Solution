import 'dart:typed_data';

import 'client.dart';
import 'command_error.dart';
import 'config.dart';
import 'handler.dart';
import 'replication.dart';
import 'resp.dart';

/// Commands about the server itself rather than any data.
class ServerCommands {
  ServerCommands(this._config, this._replication);

  final Config _config;
  final Replication _replication;

  void register(Map<String, Handler> handlers) {
    handlers['PING'] = _ping;
    handlers['ECHO'] = (client, args) => Resp.bulk(args[1]);
    handlers['CONFIG'] = _configGet;
    handlers['INFO'] = (client, args) => Resp.bulk(_replication.info());
    // redis-cli asks for command docs when it connects. An empty answer keeps it happy.
    handlers['COMMAND'] = (client, args) => Resp.emptyArray;
  }

  Uint8List _ping(Client client, List<String> args) {
    if (client.isSubscribed) {
      return Resp.bulkArray(['pong', args.length > 1 ? args[1] : '']);
    }
    return args.length > 1 ? Resp.bulk(args[1]) : Resp.simple('PONG');
  }

  Uint8List _configGet(Client client, List<String> args) {
    if (args[1].toUpperCase() != 'GET') {
      throw CommandError("ERR CONFIG subcommand '${args[1]}' isn't supported");
    }
    final pairs = <String>[];
    for (final name in args.sublist(2)) {
      final value = _config.get(name);
      if (value != null) {
        pairs
          ..add(name)
          ..add(value);
      }
    }
    return Resp.bulkArray(pairs);
  }
}
