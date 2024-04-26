import 'dart:async';
import 'dart:typed_data';

import 'client.dart';
import 'command_error.dart';
import 'resp.dart';

class _Waiter {
  _Waiter(this.client, this.check, this.onTimeout, this.onFinish);

  final Client client;
  final Uint8List? Function() check;
  final Uint8List Function() onTimeout;
  final void Function()? onFinish;
  final Completer<Uint8List?> completer = Completer<Uint8List?>();
  Timer? timer;
  bool done = false;
}

/// Clients parked in BLPOP, XREAD BLOCK and WAIT.
///
/// A blocked command hands over a check that either produces its reply or
/// returns null when it still has to wait. After every command (and every
/// timeout) [wake] runs the checks again, oldest waiter first, so the client
/// that has waited longest is served first. Because the checks run after the
/// command that made them ready has finished, an RPUSH still reports the
/// length right after its own push.
class Blocking {
  final List<_Waiter> _waiters = [];

  /// Runs [check] now. If it isn't ready, waits until it is, or until
  /// [timeoutMillis] pass (null means forever), and then replies with
  /// [onTimeout]. [onFinish] runs exactly once, however it ends.
  FutureOr<Uint8List?> block(
    Client client, {
    required Uint8List? Function() check,
    required Uint8List Function() onTimeout,
    int? timeoutMillis,
    void Function()? onFinish,
  }) {
    Uint8List? ready;
    try {
      ready = check();
    } catch (_) {
      onFinish?.call();
      rethrow;
    }
    if (ready != null || client.mustNotBlock || (timeoutMillis != null && timeoutMillis <= 0)) {
      try {
        return ready ?? onTimeout();
      } finally {
        onFinish?.call();
      }
    }

    final waiter = _Waiter(client, check, onTimeout, onFinish);
    _waiters.add(waiter);
    if (timeoutMillis != null) {
      waiter.timer = Timer(Duration(milliseconds: timeoutMillis), () {
        if (!waiter.done) {
          _finish(waiter, waiter.onTimeout());
          wake(); // the next client in line may be able to go now
        }
      });
    }
    return waiter.completer.future;
  }

  void wake() {
    var progress = _waiters.isNotEmpty;
    while (progress) {
      progress = false;
      for (final waiter in List.of(_waiters)) {
        if (waiter.done) {
          continue;
        }
        Uint8List? reply;
        try {
          reply = waiter.check();
        } on CommandError catch (e) {
          reply = Resp.error(e.message);
        }
        if (reply != null) {
          _finish(waiter, reply);
          progress = true;
        }
      }
    }
  }

  /// A blocked client went away, so it shouldn't take anything any more.
  void cancel(Client client) {
    for (final waiter in List.of(_waiters)) {
      if (waiter.client == client && !waiter.done) {
        _finish(waiter, null);
      }
    }
  }

  void _finish(_Waiter waiter, Uint8List? reply) {
    waiter.done = true;
    waiter.timer?.cancel();
    _waiters.remove(waiter);
    waiter.onFinish?.call();
    waiter.completer.complete(reply);
  }
}

/// Turns a timeout in (possibly fractional) milliseconds into a Timer-friendly
/// value. Null means wait forever.
int? timerMillis(double millis) {
  if (millis.isNaN) {
    return 0;
  }
  // About a century. Anything longer may as well be forever, and stays clear of overflow.
  if (millis > 3.2e12) {
    return null;
  }
  return millis.ceil();
}
