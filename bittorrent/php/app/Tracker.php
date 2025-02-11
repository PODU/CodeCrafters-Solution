<?php

declare(strict_types=1);

/** Asks an HTTP tracker which peers have the torrent. */
final class Tracker
{
    private function __construct()
    {
    }

    /** @return list<string> peers as "ip:port" */
    public static function peers(string $trackerUrl, string $infoHash, int $bytesLeft): array
    {
        $query = 'info_hash=' . self::percentEncode($infoHash)
            . '&peer_id=' . PeerConnection::ourPeerId()
            . '&port=6881&uploaded=0&downloaded=0'
            . "&left=$bytesLeft"
            . '&compact=1';
        $url = $trackerUrl . (str_contains($trackerUrl, '?') ? '&' : '?') . $query;

        $context = stream_context_create(['http' => [
            'method' => 'GET',
            'timeout' => 20,
            'follow_location' => 1,
            'ignore_errors' => true, // give us the body on 4xx/5xx too, so we can report the status
        ]]);
        $body = @file_get_contents($url, false, $context);
        if ($body === false) {
            $error = error_get_last()['message'] ?? 'unknown error';
            throw new RuntimeException("couldn't reach the tracker: $error");
        }

        $status = self::lastStatus(function_exists('http_get_last_response_headers')
            ? (http_get_last_response_headers() ?? [])
            // Before PHP 8.4 the headers land in a magic local variable. Fetched
            // this way so newer PHPs don't flag the deprecated name.
            : (get_defined_vars()['http_response_header'] ?? []));
        if ($status !== 200) {
            throw new RuntimeException("tracker answered with HTTP $status");
        }

        $answer = Torrent::dictionary(Bencode::decode($body));
        $reason = $answer->get('failure reason');
        if (is_string($reason)) {
            throw new RuntimeException("tracker refused: $reason");
        }
        $peers = $answer->get('peers');
        if (!is_string($peers)) {
            throw new RuntimeException("tracker didn't send a compact peer list");
        }
        return self::decodeCompactPeers($peers);
    }

    // Last status line wins, so redirects are skipped over.
    private static function lastStatus(array $headers): int
    {
        $status = 0;
        foreach ($headers as $header) {
            if (preg_match('#^HTTP/\S+\s+(\d{3})#', $header, $match) === 1) {
                $status = (int) $match[1];
            }
        }
        return $status;
    }

    /**
     * Compact format: 6 bytes per peer, a 4-byte IPv4 address then a 2-byte big-endian port.
     *
     * @return list<string>
     */
    private static function decodeCompactPeers(string $compact): array
    {
        $peers = [];
        for ($i = 0; $i + 6 <= strlen($compact); $i += 6) {
            $ip = implode('.', array_map(ord(...), str_split(substr($compact, $i, 4))));
            $port = unpack('n', substr($compact, $i + 4, 2))[1];
            $peers[] = "$ip:$port";
        }
        return $peers;
    }

    // rawurlencode() is binary-safe: unreserved chars stay, every other byte becomes %XX.
    private static function percentEncode(string $bytes): string
    {
        return rawurlencode($bytes);
    }
}
