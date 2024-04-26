import 'dart:async';
import 'dart:typed_data';

import 'client.dart';

/// Returns the encoded reply, or null when nothing should be sent back.
/// Blocking commands return a Future that completes with the reply.
typedef Handler = FutureOr<Uint8List?> Function(Client client, List<String> args);
