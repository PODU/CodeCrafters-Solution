<?php
// The keyspace. Commands run one at a time on the single event loop, so each is atomic.
//
// Careful: PHP turns array keys like "123" into integers, so every loop over
// keys casts them back to strings.

final class Clock
{
    /** Epoch milliseconds. */
    public static function now(): int
    {
        return (int) floor(microtime(true) * 1000);
    }

    /** The epoch milliseconds $millis from now, or null (forever) if that's past what an int holds. */
    public static function after(int $millis): ?int
    {
        $now = self::now();
        return $millis > PHP_INT_MAX - $now ? null : $now + $millis;
    }
}

/** A list value. An object, so it can be changed in place. */
final class RedisList
{
    public array $items = [];
}

final class Database
{
    private array $values = [];
    private array $expiresAt = [];
    // Bumped on every change to a key. WATCH remembers these, and EXEC compares.
    private array $versions = [];
    // Set by every change, so blocked clients know to look again.
    public bool $dirty = false;

    /** The value, or null if the key is missing or has expired. */
    public function get(string $key): mixed
    {
        if (isset($this->expiresAt[$key]) && $this->expiresAt[$key] <= Clock::now()) {
            unset($this->values[$key], $this->expiresAt[$key]);
        }
        return $this->values[$key] ?? null;
    }

    /** Same as get(), but complains if the key holds some other kind of value. $type is 'string' or a class name. */
    public function getTyped(string $key, string $type): mixed
    {
        $value = $this->get($key);
        if ($value === null) {
            return null;
        }
        $matches = $type === 'string' ? is_string($value) : $value instanceof $type;
        if (!$matches) {
            throw CommandError::wrongType();
        }
        return $value;
    }

    /** Stores a value and leaves any expiry alone. SET clears it separately. */
    public function put(string $key, mixed $value): void
    {
        $this->values[$key] = $value;
        $this->touch($key);
    }

    /** $deadline in epoch milliseconds, or null for none. */
    public function expireAt(string $key, int|float|null $deadline): void
    {
        if ($deadline === null) {
            unset($this->expiresAt[$key]);
        } else {
            $this->expiresAt[$key] = $deadline;
        }
    }

    public function remove(string $key): bool
    {
        $existed = $this->get($key) !== null;
        unset($this->values[$key], $this->expiresAt[$key]);
        if ($existed) {
            $this->touch($key);
        }
        return $existed;
    }

    /** Call after changing a value in place, like pushing onto a list. */
    public function touch(string $key): void
    {
        $this->versions[$key] = ($this->versions[$key] ?? 0) + 1;
        $this->dirty = true;
    }

    public function version(string $key): int
    {
        return $this->versions[$key] ?? 0;
    }

    /** @return string[] the keys that haven't expired */
    public function keys(): array
    {
        $live = [];
        foreach (array_keys($this->values) as $key) {
            $key = (string) $key;
            if ($this->get($key) !== null) {
                $live[] = $key;
            }
        }
        return $live;
    }

    public function typeOf(string $key): string
    {
        $value = $this->get($key);
        if ($value === null) {
            return 'none';
        }
        if (is_string($value)) {
            return 'string';
        }
        if ($value instanceof RedisList) {
            return 'list';
        }
        if ($value instanceof SortedSet) {
            return 'zset';
        }
        return $value instanceof RedisStream ? 'stream' : 'unknown';
    }
}
