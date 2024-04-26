/// Thrown from inside a command. The message goes back to the client as an error reply.
class CommandError implements Exception {
  const CommandError(this.message);

  final String message;

  static const wrongType =
      CommandError('WRONGTYPE Operation against a key holding the wrong kind of value');

  @override
  String toString() => message;
}
