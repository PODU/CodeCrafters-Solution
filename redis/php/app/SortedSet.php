<?php
// Members ordered by score, with ties broken by comparing the names' bytes.

final class SortedSet
{
    /** @var array<string, float> name => score (numeric names become int keys: cast back when iterating) */
    private array $scores = [];
    /** @var array<int, array{0: float, 1: string}> [score, name], kept sorted */
    private array $ordered = [];

    private static function compare(float $score1, string $name1, float $score2, string $name2): int
    {
        if ($score1 < $score2) {
            return -1;
        }
        if ($score1 > $score2) {
            return 1;
        }
        return strcmp($name1, $name2) <=> 0;
    }

    /** The first position whose member is not less than (score, name). */
    private function lowerBound(float $score, string $name): int
    {
        $low = 0;
        $high = count($this->ordered);
        while ($low < $high) {
            $mid = ($low + $high) >> 1;
            [$s, $n] = $this->ordered[$mid];
            if (self::compare($s, $n, $score, $name) < 0) {
                $low = $mid + 1;
            } else {
                $high = $mid;
            }
        }
        return $low;
    }

    /** True when the member is new, false when only its score changed. */
    public function add(string $name, float $score): bool
    {
        $previous = $this->scores[$name] ?? null;
        $this->scores[$name] = $score;
        if ($previous !== null) {
            array_splice($this->ordered, $this->lowerBound($previous, $name), 1);
        }
        array_splice($this->ordered, $this->lowerBound($score, $name), 0, [[$score, $name]]);
        return $previous === null;
    }

    public function remove(string $name): bool
    {
        $score = $this->scores[$name] ?? null;
        if ($score === null) {
            return false;
        }
        unset($this->scores[$name]);
        array_splice($this->ordered, $this->lowerBound($score, $name), 1);
        return true;
    }

    public function score(string $name): ?float
    {
        return $this->scores[$name] ?? null;
    }

    /** Zero-based position, or null when the member isn't here. */
    public function rank(string $name): ?int
    {
        $score = $this->scores[$name] ?? null;
        return $score === null ? null : $this->lowerBound($score, $name);
    }

    public function size(): int
    {
        return count($this->scores);
    }

    /** @return string[] names from position $start to $stop, both included */
    public function range(int $start, int $stop): array
    {
        $names = [];
        foreach (array_slice($this->ordered, $start, $stop - $start + 1) as $member) {
            $names[] = $member[1];
        }
        return $names;
    }

    /** @return array<int, array{0: string, 1: float}> [name, score] pairs, in order */
    public function scores(): array
    {
        $result = [];
        foreach ($this->ordered as [$score, $name]) {
            $result[] = [$name, $score];
        }
        return $result;
    }
}
