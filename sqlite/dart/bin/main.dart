import 'dart:convert';
import 'dart:io';

import 'package:my_sqlite/database.dart';
import 'package:my_sqlite/query.dart';
import 'package:my_sqlite/sql.dart';

/// ./your_program.sh <database path> <command>
void main(List<String> args) {
  if (args.length < 2) {
    stderr.writeln('usage: ./your_program.sh <database path> <command>');
    // Setting exitCode instead of calling exit() lets stderr flush first.
    exitCode = 1;
    return;
  }

  final out = StringBuffer();
  String? error;
  Database? database;
  try {
    database = Database.open(args[0]);
    final command = args[1].trim();
    switch (command) {
      case '.dbinfo':
        _dbinfo(database, out);
      case '.tables':
        _tables(database, out);
      default:
        if (command.startsWith('.')) {
          throw QueryException('unknown command: $command');
        }
        Query(database).run(Sql.parseSelect(command), out);
    }
  } on QueryException catch (e) {
    error = e.message;
  } on FormatException catch (e) {
    error = e.message;
  } on FileSystemException catch (e) {
    error = e.osError == null ? e.message : '${e.message}: ${e.path} (${e.osError!.message})';
  } finally {
    database?.close();
  }

  // Written as UTF-8 bytes, with lines ending in "\n" even on Windows, the way the sqlite3 shell prints them.
  stdout.add(utf8.encode(out.toString()));
  if (error != null) {
    stderr.writeln('Error: $error');
    exitCode = 1;
  }
}

void _dbinfo(Database database, StringSink out) {
  final tables = database.schema().where((entry) => entry.type == 'table').length;
  out.write('database page size: ${database.pageSize}\n');
  out.write('number of tables: $tables\n');
}

/// Like the sqlite3 shell: sorted, and without SQLite's own sqlite_ tables.
void _tables(Database database, StringSink out) {
  final names = [
    for (final entry in database.schema())
      if (entry.type == 'table' && !entry.name.startsWith('sqlite_')) entry.name,
  ]..sort();
  out.write('${names.join(' ')}\n');
}
