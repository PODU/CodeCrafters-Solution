import 'dart:async';
import 'dart:io';

import 'package:codecrafters_redis/codecrafters_redis.dart';

void main(List<String> arguments) {
  // A bug in one connection shouldn't take the whole server down with it.
  runZonedGuarded(() => runServer(arguments), (error, stack) {
    stderr.writeln('Unexpected error: $error\n$stack');
  });
}
