<?php

declare(strict_types=1);

require_once __DIR__ . '/Bencode.php';
require_once __DIR__ . '/Downloader.php';
require_once __DIR__ . '/Magnet.php';
require_once __DIR__ . '/PeerConnection.php';
require_once __DIR__ . '/Torrent.php';
require_once __DIR__ . '/Tracker.php';

// Magnet links don't tell us the file size, but trackers want a "left" value, and any non-zero one does.
const UNKNOWN_LENGTH = 999;

// PHP prints warnings to stdout by default. Keep stdout for the answers only.
ini_set('display_errors', 'stderr');

function downloaderFor(Torrent $torrent, bool $withExtensions): Downloader
{
    $peers = Tracker::peers($torrent->trackerUrl, $torrent->infoHash, $torrent->length);
    return new Downloader($torrent, $peers, $withExtensions);
}

function magnetHandshake(Magnet $magnet): void
{
    foreach (Tracker::peers($magnet->requireTracker(), $magnet->infoHash, UNKNOWN_LENGTH) as $peer) {
        try {
            $connection = PeerConnection::open($peer, $magnet->infoHash, true);
            try {
                $connection->exchangeExtensionHandshakes();
                echo 'Peer ID: ' . bin2hex((string) $connection->remotePeerId()) . "\n";
                $extensionId = $connection->remoteMetadataExtensionId();
                if ($extensionId !== null) {
                    echo "Peer Metadata Extension ID: $extensionId\n";
                }
            } finally {
                $connection->close();
            }
            return;
        } catch (Throwable $e) {
            fwrite(STDERR, "Skipping peer $peer: {$e->getMessage()}\n");
        }
    }
    throw new RuntimeException("couldn't complete a handshake with any peer");
}

/** Turns a magnet link into a full torrent by asking peers for the info dictionary, one peer at a time. */
function magnetTorrent(Magnet $magnet): Torrent
{
    $trackerUrl = $magnet->requireTracker();
    foreach (Tracker::peers($trackerUrl, $magnet->infoHash, UNKNOWN_LENGTH) as $peer) {
        try {
            $connection = PeerConnection::open($peer, $magnet->infoHash, true);
            try {
                $connection->exchangeExtensionHandshakes();
                return Torrent::fromInfo($trackerUrl, $connection->fetchMetadata(), $magnet->infoHash);
            } finally {
                $connection->close();
            }
        } catch (Throwable $e) {
            fwrite(STDERR, "Skipping peer $peer: {$e->getMessage()}\n");
        }
    }
    throw new RuntimeException("no peer would give us the torrent's metadata");
}

/** Swaps bencode's raw types for ones json_encode() prints nicely: a Dict becomes an object, even when empty. */
function toJsonValue(mixed $value): mixed
{
    if ($value instanceof Dict) {
        $object = new stdClass();
        foreach ($value->entries as $key => $item) {
            $object->{(string) $key} = toJsonValue($item);
        }
        return $object;
    }
    if (is_array($value)) {
        return array_map(toJsonValue(...), $value);
    }
    return $value;
}

function pieceIndex(string $text): int
{
    if (preg_match('/^\d+$/', $text) !== 1) {
        throw new InvalidArgumentException("piece index isn't a number: $text");
    }
    return (int) $text;
}

/**
 * The download commands take "-o <output>" before their other arguments.
 *
 * @param list<string> $args
 * @return array{0: string, 1: list<string>} the output path and the arguments after it
 */
function outputAndRest(array $args, int $needed): array
{
    if (count($args) < 3 + $needed || $args[1] !== '-o') {
        throw new InvalidArgumentException("usage: $args[0] -o <output> <...>");
    }
    return [$args[2], array_slice($args, 3)];
}

/** @param list<string> $args */
function run(array $args): void
{
    switch ($args[0]) {
        case 'decode':
            $json = json_encode(
                toJsonValue(Bencode::decode($args[1])),
                JSON_UNESCAPED_SLASHES | JSON_UNESCAPED_UNICODE | JSON_INVALID_UTF8_SUBSTITUTE | JSON_THROW_ON_ERROR,
            );
            echo $json . "\n";
            break;
        case 'info':
            echo Torrent::fromFile($args[1])->describe() . "\n";
            break;
        case 'peers':
            $torrent = Torrent::fromFile($args[1]);
            foreach (Tracker::peers($torrent->trackerUrl, $torrent->infoHash, $torrent->length) as $peer) {
                echo "$peer\n";
            }
            break;
        case 'handshake':
            if (count($args) < 3) {
                throw new InvalidArgumentException('usage: handshake <torrent> <ip>:<port>');
            }
            $torrent = Torrent::fromFile($args[1]);
            $connection = PeerConnection::open($args[2], $torrent->infoHash, false);
            try {
                echo 'Peer ID: ' . bin2hex((string) $connection->remotePeerId()) . "\n";
            } finally {
                $connection->close();
            }
            break;
        case 'download_piece':
            [$output, [$path, $index]] = outputAndRest($args, 2);
            downloaderFor(Torrent::fromFile($path), false)->downloadPiece(pieceIndex($index), $output);
            break;
        case 'download':
            [$output, [$path]] = outputAndRest($args, 1);
            downloaderFor(Torrent::fromFile($path), false)->downloadAll($output);
            break;
        case 'magnet_parse':
            $magnet = Magnet::parse($args[1]);
            echo 'Tracker URL: ' . ($magnet->trackerUrl ?? '') . "\n";
            echo 'Info Hash: ' . bin2hex($magnet->infoHash) . "\n";
            break;
        case 'magnet_handshake':
            magnetHandshake(Magnet::parse($args[1]));
            break;
        case 'magnet_info':
            echo magnetTorrent(Magnet::parse($args[1]))->describe() . "\n";
            break;
        case 'magnet_download_piece':
            [$output, [$link, $index]] = outputAndRest($args, 2);
            $index = pieceIndex($index);
            downloaderFor(magnetTorrent(Magnet::parse($link)), true)->downloadPiece($index, $output);
            break;
        case 'magnet_download':
            [$output, [$link]] = outputAndRest($args, 1);
            downloaderFor(magnetTorrent(Magnet::parse($link)), true)->downloadAll($output);
            break;
        default:
            fwrite(STDERR, "Unknown command: $args[0]\n");
            exit(1);
    }
}

$args = array_slice($argv, 1);
if (count($args) < 2) {
    fwrite(STDERR, "Usage: ./your_program.sh <command> [args...]\n");
    exit(1);
}

try {
    run($args);
} catch (Throwable $e) {
    fwrite(STDERR, "Error: {$e->getMessage()}\n");
    exit(1);
}
