class StreamId implements Comparable<StreamId> {
  const StreamId(this.millis, this.sequence);

  static const zero = StreamId(0, 0);
  static const max = StreamId(9223372036854775807, 9223372036854775807);

  final int millis;
  final int sequence;

  @override
  int compareTo(StreamId other) {
    final byTime = millis.compareTo(other.millis);
    return byTime != 0 ? byTime : sequence.compareTo(other.sequence);
  }

  @override
  String toString() => '$millis-$sequence';
}

class StreamEntry {
  StreamEntry(this.id, this.fields);

  final StreamId id;
  final List<String> fields;
}

class RedisStream {
  final List<StreamEntry> entries = [];
  StreamId lastId = StreamId.zero;
}
