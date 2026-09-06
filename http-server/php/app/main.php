<?php

declare(strict_types=1);

error_reporting(E_ALL);

require_once __DIR__ . '/Request.php';
require_once __DIR__ . '/Response.php';
require_once __DIR__ . '/Routes.php';
require_once __DIR__ . '/Server.php';

// Turn warnings from file functions into exceptions, so a failed read or write
// can't slip by as a false return value. Calls silenced with @ are left alone.
set_error_handler(static function (int $severity, string $message, string $file, int $line): bool {
    if (!(error_reporting() & $severity)) {
        return false;
    }
    throw new ErrorException($message, 0, $severity, $file, $line);
});

// Several 16MB bodies can be in flight at once, which the default 128M won't hold.
ini_set('memory_limit', '1G');

/** ./your_program.sh [--directory <dir>] */
$args = array_slice($argv, 1);
$directory = null;
for ($i = 0; $i < count($args); $i++) {
    if ($args[$i] === '--directory' && $i + 1 < count($args)) {
        $directory = $args[++$i];
    } else {
        fwrite(STDERR, "usage: ./your_program.sh [--directory <dir>]\n");
        exit(1);
    }
}

// PORT only exists so several servers can run side by side locally.
$port = (int) (getenv('PORT') ?: 4221);

try {
    (new Server(new Routes($directory)))->serve($port);
} catch (Throwable $e) {
    fwrite(STDERR, 'Server stopped: ' . $e->getMessage() . "\n");
    exit(1);
}
