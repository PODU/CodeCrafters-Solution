import 'dart:io';

/// Startup settings. Anything passed as --name value lands here and can be read back with CONFIG GET.
class Config {
  Config._();

  factory Config.fromArgs(List<String> args) {
    final config = Config._();
    for (var i = 0; i + 1 < args.length; i += 2) {
      if (args[i].startsWith('--')) {
        config._values[args[i].substring(2).toLowerCase()] = args[i + 1];
      }
    }
    return config;
  }

  final Map<String, String> _values = {
    'port': '6379',
    'dir': Directory.current.absolute.path,
    'dbfilename': 'dump.rdb',
    'appendonly': 'no',
    'appenddirname': 'appendonlydir',
    'appendfilename': 'appendonly.aof',
    'appendfsync': 'everysec',
  };

  /// Null for settings we've never heard of.
  String? get(String name) => _values[name.toLowerCase()];

  int get port => int.parse(_values['port']!);

  bool get appendOnly => _values['appendonly']!.toLowerCase() == 'yes';

  /// "host port" when we're a replica, otherwise null.
  String? get replicaOf => _values['replicaof'];
}

/// Joins two path parts the way Java's Path.of(a, b) does for relative b.
String joinPath(String a, String b) {
  final separator = Platform.pathSeparator;
  if (a.endsWith('/') || a.endsWith(separator)) {
    return '$a$b';
  }
  return '$a$separator$b';
}
