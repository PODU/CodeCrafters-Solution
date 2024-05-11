import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'forwarder.dart';
import 'message.dart';

/// Listens for DNS queries over UDP and answers each one as its own asynchronous task.
class Server {
  Server(this.forwarder);

  /// Handed out when there's no upstream server, or it had nothing for us.
  static final _placeholderAddress = Uint8List.fromList([8, 8, 8, 8]);
  static const _placeholderTtl = 60;
  static const _notImplemented = 4;
  static const _formatError = 1;

  final Forwarder? forwarder; // null means answer everything ourselves

  Future<void> serve(int port) async {
    // With SO_REUSEADDR (on by default in dart:io), a second copy of the
    // server could bind the same port and quietly take some of the queries.
    // Better to fail at startup.
    final socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, port, reuseAddress: false);
    print('Listening on UDP port $port');
    await for (final _ in socket) {
      final datagram = socket.receive();
      if (datagram == null) {
        continue; // not a read event, or nothing left to read
      }
      final request = Uint8List.sublistView(datagram.data, 0, min(datagram.data.length, Message.maxSize));
      // Not awaited: forwarding can take a while, so don't make other clients wait behind it.
      unawaited(_respond(socket, request, datagram.address, datagram.port));
    }
  }

  Future<void> _respond(RawDatagramSocket socket, Uint8List request, InternetAddress address, int port) async {
    final client = '${address.address}:$port';
    try {
      final reply = await answer(request);
      if (reply != null) {
        socket.send(reply, address, port);
      }
    } on IOException catch (e) {
      stderr.writeln("Couldn't answer $client: $e");
    } catch (e, stack) {
      // A bug, such as a name we can't write back out. Log it, but keep serving everyone else.
      stderr.writeln('Error answering $client: $e\n$stack');
    }
  }

  /// Builds the reply to one request, or returns null when it's too broken to reply to.
  Future<Uint8List?> answer(Uint8List request) async {
    final Message query;
    try {
      query = Message.parse(request);
    } on FormatException {
      // We can still say "format error", as long as there's an ID to reply to.
      if (request.length < 2) {
        return null;
      }
      final id = (request[0] << 8) | request[1];
      return _reply(id, 0, false, _formatError, const [], const []);
    }

    final header = query.header;
    if (header.response) {
      return null; // someone sent us a reply; answering it could start an endless back-and-forth
    }
    if (header.opcode != 0) {
      // Only standard queries (opcode 0) are supported.
      return _reply(header.id, header.opcode, header.recursionDesired, _notImplemented, query.questions, const []);
    }

    // Ask about every question at once, so that several questions take no
    // longer than one. The answers still go out in question order.
    final perQuestion = await Future.wait([
      for (final question in query.questions) _answersFor(question, header.recursionDesired),
    ]);
    final answers = [for (final records in perQuestion) ...records];
    return _reply(header.id, 0, header.recursionDesired, 0, query.questions, answers);
  }

  Future<List<ResourceRecord>> _answersFor(Question question, bool recursionDesired) async {
    final forwarder = this.forwarder;
    if (forwarder != null) {
      final upstream = await forwarder.resolve(question, recursionDesired);
      if (upstream != null && upstream.isNotEmpty) {
        return upstream;
      }
    }
    // Nobody to ask, or they didn't know: answer A questions with a fixed address.
    if (question.type == Message.typeA && question.questionClass == Message.classIn) {
      return [
        ResourceRecord(question.name, Message.typeA, Message.classIn, _placeholderTtl, _placeholderAddress),
      ];
    }
    return const [];
  }

  static Uint8List _reply(int id, int opcode, bool recursionDesired, int responseCode, List<Question> questions,
      List<ResourceRecord> answers) {
    final header = Header(
      id: id,
      response: true,
      opcode: opcode,
      recursionDesired: recursionDesired,
      responseCode: responseCode,
    );
    return Message(header, questions, answers: answers).toBytes();
  }
}
