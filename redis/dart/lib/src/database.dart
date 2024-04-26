import 'command_error.dart';
import 'sorted_set.dart';
import 'stream.dart';

int nowMillis() => DateTime.now().millisecondsSinceEpoch;

/// The keyspace. Everything runs on one isolate's event loop, so only one
/// command touches it at a time, just like real Redis.
class Database {
  final Map<String, Object> _values = {};
  final Map<String, int> _expiresAt = {};

  // Bumped on every change to a key. WATCH remembers these, and EXEC compares.
  final Map<String, int> _versions = {};

  /// The value, or null if the key is missing or has expired.
  Object? get(String key) {
    final deadline = _expiresAt[key];
    if (deadline != null && deadline <= nowMillis()) {
      _values.remove(key);
      _expiresAt.remove(key);
    }
    return _values[key];
  }

  /// Same as get(key), but complains if the key holds some other kind of value.
  T? getAs<T extends Object>(String key) {
    final value = get(key);
    if (value == null) {
      return null;
    }
    if (value is! T) {
      throw CommandError.wrongType;
    }
    return value;
  }

  /// Stores a value and leaves any expiry alone. SET clears it separately.
  void put(String key, Object value) {
    _values[key] = value;
    touch(key);
  }

  void expireAt(String key, int? deadline) {
    if (deadline == null) {
      _expiresAt.remove(key);
    } else {
      _expiresAt[key] = deadline;
    }
  }

  bool remove(String key) {
    final existed = get(key) != null;
    _values.remove(key);
    _expiresAt.remove(key);
    if (existed) {
      touch(key);
    }
    return existed;
  }

  /// Call after changing a value in place, like pushing onto a list.
  void touch(String key) {
    _versions[key] = (_versions[key] ?? 0) + 1;
  }

  int version(String key) => _versions[key] ?? 0;

  List<String> keys() => [
        for (final key in _values.keys.toList())
          if (get(key) != null) key,
      ];

  String typeOf(String key) {
    final value = get(key);
    if (value == null) {
      return 'none';
    }
    if (value is String) {
      return 'string';
    }
    if (value is List) {
      return 'list';
    }
    if (value is SortedSet) {
      return 'zset';
    }
    return value is RedisStream ? 'stream' : 'unknown';
  }
}
