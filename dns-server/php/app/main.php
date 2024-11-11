<?php

declare(strict_types=1);

error_reporting(E_ALL);

require_once __DIR__ . '/Message.php';
require_once __DIR__ . '/Forwarder.php';
require_once __DIR__ . '/Server.php';

// Turn warnings into exceptions, so a failed call can't slip by as a false
// return value. Calls silenced with @ are left alone.
set_error_handler(static function (int $severity, string $message, string $file, int $line): bool {
    if (!(error_reporting() & $severity)) {
        return false;
    }
    throw new ErrorException($message, 0, $severity, $file, $line);
});

/**
 * "1.2.3.4:53". The port is split off at the last colon. A host name is looked
 * up once, here, so the server never blocks on a lookup while it's answering.
 */
function forwarderFor(string $address): Forwarder
{
    $colon = strrpos($address, ':');
    if ($colon === false) {
        return new Forwarder(gethostbyname($address), 53);
    }
    $portText = substr($address, $colon + 1);
    if (preg_match('/^[+-]?\d+$/', $portText) !== 1) {
        throw new InvalidArgumentException("For input string: \"$portText\"");
    }
    $port = (int) $portText;
    if ($port < 0 || $port > 0xFFFF) {
        throw new InvalidArgumentException("port out of range:$port");
    }
    return new Forwarder(gethostbyname(substr($address, 0, $colon)), $port);
}

/** ./your_program.sh [--resolver <ip>:<port>] */
$args = array_slice($argv, 1);
$forwarder = null;
for ($i = 0; $i < count($args); $i++) {
    if ($args[$i] === '--resolver' && $i + 1 < count($args)) {
        $forwarder = forwarderFor($args[++$i]);
    } else {
        fwrite(STDERR, "usage: ./your_program.sh [--resolver <ip>:<port>]\n");
        exit(1);
    }
}

// PORT only exists so several servers can run side by side locally.
$port = (int) (getenv('PORT') ?: 2053);

try {
    (new Server($forwarder))->serve($port);
} catch (Throwable $e) {
    fwrite(STDERR, 'Server stopped: ' . $e->getMessage() . "\n");
    exit(1);
}
