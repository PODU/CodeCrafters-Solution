import 'dart:io';

import 'package:my_http_server/routes.dart';
import 'package:my_http_server/server.dart';

/// ./your_program.sh [--directory <dir>]
Future<void> main(List<String> args) async {
  String? directory;
  for (var i = 0; i < args.length; i++) {
    if (args[i] == '--directory' && i + 1 < args.length) {
      directory = args[++i];
    } else {
      stderr.writeln('usage: ./your_program.sh [--directory <dir>]');
      // Setting exitCode instead of calling exit() lets stderr flush first.
      exitCode = 1;
      return;
    }
  }

  // PORT is only for running several servers side by side locally. CodeCrafters uses 4221.
  final port = int.parse(Platform.environment['PORT'] ?? '4221');
  try {
    await Server(Routes(directory)).serve(port);
  } on SocketException catch (e) {
    stderr.writeln('Server stopped: ${e.message}');
    exitCode = 1;
  }
}
