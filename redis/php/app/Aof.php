<?php
// The append-only file: every write, in the same format clients send it, so it
// can be replayed after a restart. A manifest next to it says which file is the
// one currently being written to.

final class Aof
{
    /** @param resource $handle */
    private function __construct(private $handle, private bool $syncEveryWrite)
    {
    }

    /**
     * Sets up the directory, manifest and file if they're missing, and replays whatever is already there.
     * @param Closure $replay fn(array $command): void
     */
    public static function open(Config $config, Closure $replay): self
    {
        $directory = $config->get('dir') . '/' . $config->get('appenddirname');
        $baseName = (string) $config->get('appendfilename');
        $manifest = $directory . '/' . $baseName . '.manifest';

        if (file_exists($manifest)) {
            $fileName = self::incrementalFileIn($manifest, $baseName);
        } else {
            if (!is_dir($directory) && !mkdir($directory, 0777, true) && !is_dir($directory)) {
                throw new RuntimeException("couldn't create {$directory}");
            }
            $fileName = $baseName . '.1.incr.aof';
            file_put_contents($directory . '/' . $fileName, '');
            file_put_contents($manifest, "file {$fileName} seq 1 type i\n");
        }

        $file = $directory . '/' . $fileName;
        if (file_exists($file)) {
            self::replayFrom($file, $replay);
        }
        $handle = fopen($file, 'ab');
        if ($handle === false) {
            throw new RuntimeException("couldn't open {$file}");
        }
        return new self($handle, strcasecmp((string) $config->get('appendfsync'), 'always') === 0);
    }

    public function append(array $command): void
    {
        $bytes = Resp::bulkArray($command);
        $written = 0;
        while ($written < strlen($bytes)) {
            $n = fwrite($this->handle, $written === 0 ? $bytes : substr($bytes, $written));
            if ($n === false || $n === 0) {
                throw new RuntimeException("couldn't write to the append-only file");
            }
            $written += $n;
        }
        if ($this->syncEveryWrite) {
            // "always" means it must be on disk before the client hears back.
            fflush($this->handle);
            fsync($this->handle);
        }
    }

    /** Manifest lines look like: file appendonly.aof.1.incr.aof seq 1 type i */
    private static function incrementalFileIn(string $manifest, string $baseName): string
    {
        $contents = file_get_contents($manifest);
        $found = null;
        foreach (preg_split('/\r\n|\r|\n/', $contents === false ? '' : $contents) as $line) {
            $words = preg_split('/[ \t\n\x0B\f\r]+/', trim($line, "\x00..\x20"));
            $name = null;
            $type = null;
            for ($i = 0; $i + 1 < count($words); $i += 2) {
                if ($words[$i] === 'file') {
                    $name = $words[$i + 1];
                } elseif ($words[$i] === 'type') {
                    $type = $words[$i + 1];
                }
            }
            if ($type === 'i' && $name !== null) {
                $found = $name; // if there are several, the last one is the newest
            }
        }
        return $found ?? $baseName . '.1.incr.aof';
    }

    private static function replayFrom(string $file, Closure $replay): void
    {
        $data = file_get_contents($file);
        if ($data === false) {
            return;
        }
        $pos = 0;
        while (true) {
            try {
                $parsed = RespParser::parse($data, $pos);
            } catch (ProtocolError $e) {
                echo "Stopped replaying the append-only file: {$e->getMessage()}\n";
                return;
            }
            // A crash can leave half a command at the end. Everything before it still counts.
            if ($parsed === null) {
                return;
            }
            [$command, $pos] = $parsed;
            if (count($command) > 0) {
                $replay($command);
            }
        }
    }
}
