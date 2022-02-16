<?php

declare(strict_types=1);

error_reporting(E_ALL);

// var_export() prints floats with the fewest digits that read back the same.
// Values relies on that, and -1 is the default, but php.ini can change it.
ini_set('serialize_precision', '-1');

require_once __DIR__ . '/Cursor.php';
require_once __DIR__ . '/Page.php';
require_once __DIR__ . '/Database.php';
require_once __DIR__ . '/BTree.php';
require_once __DIR__ . '/Records.php';
require_once __DIR__ . '/Values.php';
require_once __DIR__ . '/Sql.php';
require_once __DIR__ . '/Query.php';

// Turn warnings into exceptions, so a failed call can't slip by as a false
// return value. Calls silenced with @ are left alone.
set_error_handler(static function (int $severity, string $message, string $file, int $line): bool {
    if (!(error_reporting() & $severity)) {
        return false;
    }
    throw new ErrorException($message, 0, $severity, $file, $line);
});

function dbinfo(Database $database): string
{
    $tables = count(array_filter($database->schema(), static fn (SchemaEntry $entry): bool => $entry->type === 'table'));
    return "database page size: $database->pageSize\n"
        . "number of tables: $tables\n";
}

/** Like the sqlite3 shell: tables and views, sorted, and without SQLite's own sqlite_ tables. */
function tables(Database $database): string
{
    $names = [];
    foreach ($database->schema() as $entry) {
        if (($entry->type === 'table' || $entry->type === 'view') && !str_starts_with($entry->name, 'sqlite_')) {
            $names[] = $entry->name;
        }
    }
    sort($names, SORT_STRING);
    return implode(' ', $names) . "\n";
}

/**
 * The SQL with a marker under byte $offset, laid out the way the sqlite3
 * shell does it: at most 78 bytes of SQL, starting no more than 50 bytes
 * before the marker, with the marker's label on whichever side has room.
 */
function errorContext(string $sql, ?int $offset): string
{
    if ($offset === null) {
        return '';
    }
    while ($offset > 50) {
        $offset--;
        $sql = substr($sql, 1);
        while ($sql !== '' && (ord($sql[0]) & 0xC0) === 0x80) {
            $sql = substr($sql, 1); // don't start halfway through a UTF-8 character
            $offset--;
        }
    }
    $length = strlen($sql);
    if ($length > 78) {
        $length = 78;
        while ($length > 0 && (ord($sql[$length]) & 0xC0) === 0x80) {
            $length--;
        }
    }
    $code = preg_replace('/\s/', ' ', substr($sql, 0, $length));
    return $offset < 25
        ? "\n  $code\n  " . str_repeat(' ', $offset) . '^--- error here'
        : "\n  $code\n  " . str_repeat(' ', $offset - 14) . 'error here ---^';
}

/** ./your_program.sh <database path> <command> */
if ($argc < 3) {
    fwrite(STDERR, "usage: ./your_program.sh <database path> <command>\n");
    exit(1);
}

try {
    $database = Database::open($argv[1]);
    try {
        $command = trim($argv[2]);
        $output = match ($command) {
            '.dbinfo' => dbinfo($database),
            '.tables' => tables($database),
            default => str_starts_with($command, '.')
                ? throw new QueryException("unknown command: $command")
                : (new Query($database))->run(Sql::parseSelect($command)),
        };
        // Lines end in "\n" even on Windows, the way the sqlite3 shell prints them.
        fwrite(STDOUT, $output);
    } finally {
        $database->close();
    }
} catch (QueryException $e) {
    // Like the sqlite3 shell, which says the statement failed "in prepare",
    // and points at the spot in the SQL when it knows where that is.
    fwrite(STDERR, 'Error: in prepare, ' . $e->getMessage() . errorContext($command, $e->offset) . "\n");
    exit(1);
} catch (InvalidArgumentException | DatabaseException $e) {
    fwrite(STDERR, 'Error: ' . $e->getMessage() . "\n");
    exit(1);
}
