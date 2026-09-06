<?php

declare(strict_types=1);

/**
 * The endpoints:
 *   GET  /                  200, empty
 *   GET  /echo/{text}       the text back, as text/plain
 *   GET  /user-agent        the User-Agent header back
 *   GET  /files/{name}      a file from the --directory
 *   POST /files/{name}      saves the body as a file in the --directory
 * HEAD works wherever GET does.
 */
final class Routes
{
    /** Absolute and normalized, or null when --directory wasn't given. */
    private readonly ?string $directory;

    public function __construct(?string $directory)
    {
        $this->directory = $directory === null
            ? null
            : self::normalize(str_starts_with($directory, '/') ? $directory : getcwd() . '/' . $directory);
    }

    public function handle(Request $request): Response
    {
        $path = $request->path();
        $method = $request->method === 'HEAD' ? 'GET' : $request->method;

        if ($path === '/') {
            return $method === 'GET' ? new Response(200) : self::notAllowed('GET, HEAD');
        }
        if (str_starts_with($path, '/echo/')) {
            return $method === 'GET' ? Response::text(substr($path, strlen('/echo/'))) : self::notAllowed('GET, HEAD');
        }
        if ($path === '/user-agent') {
            return $method === 'GET' ? Response::text($request->header('User-Agent') ?? '') : self::notAllowed('GET, HEAD');
        }
        if (str_starts_with($path, '/files/') && $this->directory !== null) {
            // PHP caches stat() results, and files can change under us between requests.
            clearstatcache();
            $name = substr($path, strlen('/files/'));
            return match ($method) {
                'GET' => $this->readFile($name),
                'POST' => $this->writeFile($name, $request->body),
                default => self::notAllowed('GET, HEAD, POST'),
            };
        }
        return new Response(404);
    }

    private function readFile(string $name): Response
    {
        $file = $this->resolve($name);
        if ($file === null || !is_file($file)) {
            return new Response(404);
        }
        try {
            return (new Response(200))->body('application/octet-stream', file_get_contents($file));
        } catch (ErrorException $e) {
            clearstatcache();
            if (!file_exists($file)) {
                return new Response(404); // deleted just now
            }
            throw $e;
        }
    }

    private function writeFile(string $name, string $content): Response
    {
        $file = $this->resolve($name);
        if ($file === null || is_dir($file)) {
            return new Response(403);
        }
        if (!is_dir(dirname($file))) {
            mkdir(dirname($file), 0777, true);
        }
        file_put_contents($file, $content);
        return new Response(201);
    }

    /**
     * Maps a name from the URL to a file in the directory. Returns null for
     * names that would escape it, like "../../etc/passwd".
     */
    private function resolve(string $name): ?string
    {
        $decoded = self::percentDecode($name);
        if ($decoded === null || $decoded === '' || str_contains($decoded, "\0")) {
            return null;
        }
        // As with Java's Path.resolve, an absolute name replaces the directory instead of going under it.
        $file = self::normalize(str_starts_with($decoded, '/') ? $decoded : $this->directory . '/' . $decoded);
        $inside = rtrim($this->directory, '/') . '/';
        return str_starts_with($file, $inside) && $file !== $this->directory ? $file : null;
    }

    /**
     * Like Java's Path.normalize() on an absolute path: drops "." and empty
     * segments and resolves "..", all without touching the disk.
     */
    private static function normalize(string $absolutePath): string
    {
        $segments = [];
        foreach (explode('/', $absolutePath) as $segment) {
            if ($segment === '..') {
                array_pop($segments);
            } elseif ($segment !== '' && $segment !== '.') {
                $segments[] = $segment;
            }
        }
        return '/' . implode('/', $segments);
    }

    /** Turns %2F and friends back into characters. Returns null if an escape is broken. */
    private static function percentDecode(string $text): ?string
    {
        if (!str_contains($text, '%')) {
            return $text;
        }
        $out = '';
        for ($i = 0, $length = strlen($text); $i < $length; $i++) {
            if ($text[$i] !== '%') {
                $out .= $text[$i];
                continue;
            }
            $hex = substr($text, $i + 1, 2);
            if (strlen($hex) < 2 || strspn($hex, '0123456789abcdefABCDEF') !== 2) {
                return null;
            }
            $out .= chr(hexdec($hex));
            $i += 2;
        }
        return $out;
    }

    private static function notAllowed(string $allowed): Response
    {
        return (new Response(405))->header('Allow', $allowed);
    }

    /**
     * Picks gzip if the client's Accept-Encoding lists it, like "deflate, gzip;q=0.8".
     * A q of 0 means "not this one".
     */
    public static function acceptsGzip(Request $request): bool
    {
        $accepted = $request->header('Accept-Encoding');
        if ($accepted === null) {
            return false;
        }
        foreach (explode(',', $accepted) as $entry) {
            $parts = explode(';', $entry);
            if (strtolower(trim($parts[0])) !== 'gzip') {
                continue;
            }
            foreach (array_slice($parts, 1) as $parameter) {
                $parameter = strtolower(trim($parameter));
                if (str_starts_with($parameter, 'q=')) {
                    $q = substr($parameter, 2);
                    return is_numeric($q) && (float) $q > 0;
                }
            }
            return true;
        }
        return false;
    }
}
