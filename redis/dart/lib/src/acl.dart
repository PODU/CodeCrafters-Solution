import 'dart:typed_data';

import 'client.dart';
import 'command_error.dart';
import 'handler.dart';
import 'resp.dart';
import 'sha256.dart';

class _User {
  bool noPassword = false;
  final List<String> passwordHashes = [];
}

/// Users, their passwords, and AUTH.
class Acl {
  Acl() {
    // Out of the box the default user needs no password, so everyone gets in.
    _users['default'] = _User()..noPassword = true;
  }

  final Map<String, _User> _users = {};

  /// Whether a brand new connection starts out logged in.
  bool get passwordlessLogin => _users['default']!.noPassword;

  void register(Map<String, Handler> handlers) {
    handlers['ACL'] = _acl;
    handlers['AUTH'] = _auth;
  }

  Uint8List _acl(Client client, List<String> args) {
    switch (args[1].toUpperCase()) {
      case 'WHOAMI':
        return Resp.bulk(client.username);
      case 'GETUSER':
        return _describe(args[2]);
      case 'SETUSER':
        final user = _users.putIfAbsent(args[2], _User.new);
        for (final rule in args.sublist(3)) {
          _apply(user, rule);
        }
        return Resp.ok;
      default:
        throw CommandError("ERR unknown subcommand '${args[1]}'");
    }
  }

  Uint8List _describe(String name) {
    final user = _users[name];
    if (user == null) {
      return Resp.nullBulk;
    }
    return Resp.array([
      Resp.bulk('flags'),
      Resp.bulkArray(user.noPassword ? ['nopass'] : const <String>[]),
      Resp.bulk('passwords'),
      Resp.bulkArray(user.passwordHashes),
    ]);
  }

  static void _apply(_User user, String rule) {
    final lower = rule.toLowerCase();
    if (rule.startsWith('>')) {
      user.passwordHashes.add(_hash(rule.substring(1)));
      user.noPassword = false;
    } else if (rule.startsWith('<')) {
      user.passwordHashes.remove(_hash(rule.substring(1)));
    } else if (lower == 'nopass') {
      user.noPassword = true;
      user.passwordHashes.clear();
    } else if (lower == 'resetpass') {
      user.noPassword = false;
      user.passwordHashes.clear();
    } else if (lower != 'on' && lower != 'off') {
      throw CommandError("ERR Error in ACL SETUSER modifier '$rule': Syntax error");
    }
  }

  /// AUTH password, or AUTH username password.
  Uint8List _auth(Client client, List<String> args) {
    if (args.length < 2) {
      throw RangeError('AUTH needs a password');
    }
    final name = args.length > 2 ? args[1] : 'default';
    final password = args.last;

    final user = _users[name];
    if (user == null || !(user.noPassword || user.passwordHashes.contains(_hash(password)))) {
      return Resp.error('WRONGPASS invalid username-password pair or user is disabled.');
    }
    client.authenticated = true;
    client.username = name;
    return Resp.ok;
  }

  // Like Redis, we only ever keep the hash of a password, never the password itself.
  static String _hash(String text) => sha256Hex(latin1Bytes(text));
}
