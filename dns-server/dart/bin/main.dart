import 'dart:io';

import 'package:my_dns_server/forwarder.dart';
import 'package:my_dns_server/server.dart';

/// ./your_program.sh [--resolver <ip>:<port>]
Future<void> main(List<String> args) async {
  (String, int)? resolver;
  for (var i = 0; i < args.length; i++) {
    if (args[i] == '--resolver' && i + 1 < args.length) {
      resolver = _parseAddress(args[++i]);
    } else {
      stderr.writeln('usage: ./your_program.sh [--resolver <ip>:<port>]');
      // Setting exitCode instead of calling exit() lets stderr flush first.
      exitCode = 1;
      return;
    }
  }

  // PORT is only for running several servers side by side locally. CodeCrafters uses 2053.
  final port = int.parse(Platform.environment['PORT'] ?? '2053');
  try {
    final forwarder = resolver == null ? null : Forwarder(await _lookup(resolver.$1), resolver.$2);
    await Server(forwarder).serve(port);
  } on SocketException catch (e) {
    stderr.writeln('Server stopped: ${e.message}');
    exitCode = 1;
  }
}

/// "1.2.3.4:53". The port is split off at the last colon.
(String, int) _parseAddress(String address) {
  final colon = address.lastIndexOf(':');
  if (colon < 0) {
    return (address, 53);
  }
  final port = int.parse(address.substring(colon + 1), radix: 10);
  RangeError.checkValueInInterval(port, 0, 0xFFFF, 'port');
  return (address.substring(0, colon), port);
}

Future<InternetAddress> _lookup(String host) async {
  // An IPv6 address comes in brackets when it has a port after it, as in [::1]:53.
  if (host.startsWith('[') && host.endsWith(']')) {
    host = host.substring(1, host.length - 1);
  }
  final addresses = await InternetAddress.lookup(host);
  // A name like localhost can have both kinds of address. Prefer IPv4, as DNS servers nearly always listen on it.
  return addresses.firstWhere((a) => a.type == InternetAddressType.IPv4, orElse: () => addresses.first);
}
