import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'message.dart';

/// Passes questions on to another DNS server. That server only answers
/// messages with a single question in them, so each question goes on its own.
class Forwarder {
  Forwarder(this.address, this.port);

  // Clients usually give up after about two seconds, so leave time to answer them anyway.
  static const timeout = Duration(seconds: 1);

  static final _random = Random();

  final InternetAddress address;
  final int port;

  /// The upstream server's answers to one question, or null if it never replied.
  Future<List<ResourceRecord>?> resolve(Question question, bool recursionDesired) async {
    // A fresh ID for each query, so a late reply to some earlier query can't be mistaken for this one.
    final id = _random.nextInt(0x10000);
    final query = Message(Header(id: id, recursionDesired: recursionDesired), [question]).toBytes();

    // Each query gets its own socket, so replies can't get mixed up between queries.
    final any = address.type == InternetAddressType.IPv6 ? InternetAddress.anyIPv6 : InternetAddress.anyIPv4;
    final socket = await RawDatagramSocket.bind(any, 0);
    final events = StreamIterator(socket);
    try {
      socket.send(query, address, port);
      final waited = Stopwatch()..start();
      while (waited.elapsed < timeout) {
        final bool more;
        try {
          // Stray packets don't get to stretch the wait past the deadline.
          more = await events.moveNext().timeout(timeout - waited.elapsed);
        } on TimeoutException {
          return null;
        } on SocketException {
          // Windows reports an ICMP "port unreachable" as a receive error. To us it's just no reply yet.
          continue;
        }
        if (!more) {
          return null; // the socket closed under us
        }
        final datagram = socket.receive();
        if (datagram == null) {
          continue; // not a read event, or nothing left to read
        }
        final Message reply;
        try {
          reply = Message.parse(Uint8List.sublistView(datagram.data, 0, min(datagram.data.length, Message.maxSize)));
        } on FormatException {
          continue;
        }
        if (reply.header.response && reply.header.id == id) {
          return reply.answers;
        }
      }
      return null;
    } finally {
      await events.cancel();
      socket.close();
    }
  }
}
