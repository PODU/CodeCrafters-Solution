<?php
// Startup settings. Anything passed as --name value lands here and can be read back with CONFIG GET.

final class Config
{
    private array $values;

    private function __construct()
    {
        $cwd = getcwd();
        $this->values = [
            'port' => '6379',
            'dir' => $cwd === false ? '.' : $cwd,
            'dbfilename' => 'dump.rdb',
            'appendonly' => 'no',
            'appenddirname' => 'appendonlydir',
            'appendfilename' => 'appendonly.aof',
            'appendfsync' => 'everysec',
        ];
    }

    /** $args is argv without the script name. */
    public static function fromArgs(array $args): self
    {
        $config = new self();
        $args = array_values($args);
        for ($i = 0; $i + 1 < count($args); $i += 2) {
            $name = (string) $args[$i];
            if (str_starts_with($name, '--')) {
                $config->values[strtolower(substr($name, 2))] = (string) $args[$i + 1];
            }
        }
        return $config;
    }

    /** Null for settings we've never heard of. */
    public function get(string $name): ?string
    {
        $value = $this->values[strtolower($name)] ?? null;
        return $value === null ? null : (string) $value;
    }

    public function port(): int
    {
        return (int) $this->values['port'];
    }

    public function appendOnly(): bool
    {
        return strcasecmp((string) $this->values['appendonly'], 'yes') === 0;
    }

    /** "host port" when we're a replica, otherwise null. */
    public function replicaOf(): ?string
    {
        return $this->get('replicaof');
    }
}
