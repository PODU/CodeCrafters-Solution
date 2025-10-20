import 'dart:async';
import 'dart:io';

import 'byte_reader.dart';
import 'request.dart';
import 'response.dart';
import 'routes.dart';

/// Accepts TCP connections and serves HTTP requests on them. Each connection
/// is its own asynchronous task, so a slow client never holds up the others.
class Server {
  Server(this.routes);

  /// How long a kept-alive connection may sit idle before we close it.
  static const idleTimeout = Duration(seconds: 30);

  final Routes routes;

  Future<void> serve(int port) async {
    // The tester restarts the program often. Without SO_REUSEADDR, binding
    // can fail while the previous run's sockets are still winding down.
    // dart:io sets SO_REUSEADDR on every listening socket itself on Linux and
    // macOS, so there's no option to pass. (shared: true is something else:
    // it lets several isolates bind the same port at once.)
    final serverSocket = await ServerSocket.bind(InternetAddress.anyIPv4, port);
    print('Listening on port $port');
    await for (final socket in serverSocket) {
      // Not awaited: the loop goes straight back to accepting the next connection.
      unawaited(_handleConnection(socket).catchError((Object e) {
        stderr.writeln('Connection failed: $e');
      }));
    }
  }

  Future<void> _handleConnection(Socket socket) async {
    final input = ByteReader(socket, idleTimeout);
    // Write errors also show up as a failed flush() below, so done's copy of them can be dropped.
    socket.done.ignore();
    try {
      while (true) {
        final Request? request;
        try {
          request = await Request.read(input);
        } on BadRequest catch (e) {
          await (Response(e.status)..setHeader('Connection', 'close')).writeTo(socket, includeBody: true);
          return;
        }
        if (request == null) {
          return; // the client hung up
        }

        final keepAlive = request.keepAlive;
        Response response;
        try {
          response = await routes.handle(request);
          if (response.hasBody && Routes.acceptsGzip(request)) {
            response.compress();
          }
        } on IOException catch (e) {
          stderr.writeln('Error handling ${request.method} ${request.target}: $e');
          response = Response(500);
        }
        if (!keepAlive) {
          response.setHeader('Connection', 'close');
        } else if (request.version == 'HTTP/1.0') {
          response.setHeader('Connection', 'keep-alive'); // 1.0 clients need to be told it stays open
        }
        await response.writeTo(socket, includeBody: request.method != 'HEAD');
        if (!keepAlive) {
          return;
        }
      }
    } on TimeoutException {
      // Nothing came in for a while, so let the connection go.
    } on IOException {
      // The client went away mid-request or mid-response. Nothing to tell them.
    } finally {
      await input.cancel();
      socket.destroy();
    }
  }
}
