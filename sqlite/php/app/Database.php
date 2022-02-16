<?php

declare(strict_types=1);

/** Thrown when the file can't be read as a database, like Java's IOException in the original. */
final class DatabaseException extends RuntimeException
{
}

/** A row of sqlite_schema: one table, index, view or trigger. */
final class SchemaEntry
{
    public function __construct(
        public readonly string $type,
        public readonly string $name,
        public readonly string $tableName,
        public readonly int $rootPage,
        public readonly ?string $sql,
    ) {
    }
}

/** A SQLite database file, opened read-only. See https://www.sqlite.org/fileformat.html */
final class Database
{
    private const MAGIC = "SQLite format 3\0";
    private const CACHE_SIZE = 256;

    public readonly int $pageSize;
    /** The page size minus the bytes some extensions reserve at the end of each page. */
    public readonly int $usableSize;
    public readonly string $textEncoding; // 'UTF-8', 'UTF-16LE' or 'UTF-16BE'

    /**
     * Lookups by rowid keep coming back to the same few interior pages, so keep
     * the most recently used pages around. PHP arrays remember insertion order,
     * so the least recently used page is always the first key.
     *
     * @var array<int, Page>
     */
    private array $cache = [];

    /** @param resource $file */
    private function __construct(private $file, string $header)
    {
        if (!str_starts_with($header, self::MAGIC)) {
            throw new DatabaseException('file is not a database');
        }
        $size = (new Cursor($header, 16))->u16();
        $this->pageSize = $size === 1 ? 65536 : $size; // 65536 doesn't fit in two bytes, so it's stored as 1
        $this->usableSize = $this->pageSize - ord($header[20]);
        $this->textEncoding = match ((new Cursor($header, 56))->u32()) {
            2 => 'UTF-16LE',
            3 => 'UTF-16BE',
            default => 'UTF-8',
        };
    }

    public static function open(string $path): self
    {
        $file = is_file($path) ? @fopen($path, 'rb') : false;
        if ($file === false) {
            throw new DatabaseException($path); // Java's NoSuchFileException says just the path, too
        }
        $header = self::readFully($file, 0, 100);
        if (strlen($header) < 100) {
            fclose($file);
            throw new DatabaseException('file is not a database');
        }
        return new self($file, $header);
    }

    /** Pages are numbered from 1. */
    public function page(int $number): Page
    {
        if (isset($this->cache[$number])) {
            $page = $this->cache[$number];
            unset($this->cache[$number]);
            $this->cache[$number] = $page; // move it to the most recently used end
            return $page;
        }
        $data = self::readFully($this->file, ($number - 1) * $this->pageSize, $this->pageSize);
        if (strlen($data) < $this->pageSize) {
            throw new DatabaseException("page $number is past the end of the file");
        }
        $page = new Page($number, $data);
        $this->cache[$number] = $page;
        if (count($this->cache) > self::CACHE_SIZE) {
            unset($this->cache[array_key_first($this->cache)]);
        }
        return $page;
    }

    /** @return list<SchemaEntry> sqlite_schema is an ordinary table whose b-tree is rooted at page 1. */
    public function schema(): array
    {
        $entries = [];
        (new BTree($this))->scanTable(1, function (int $rowid, string $payload) use (&$entries): void {
            $row = Records::decode($payload, $this->textEncoding);
            $entries[] = new SchemaEntry($row[0], $row[1], $row[2], $row[3] ?? 0, $row[4]);
        });
        return $entries;
    }

    public function close(): void
    {
        fclose($this->file);
    }

    /**
     * fread() can come back short, so keep reading until the bytes are all in.
     * Returns fewer bytes only at the end of the file.
     *
     * @param resource $file
     */
    private static function readFully($file, int $offset, int $length): string
    {
        if (fseek($file, $offset) !== 0) {
            return '';
        }
        $data = '';
        while (strlen($data) < $length && !feof($file)) {
            $chunk = fread($file, $length - strlen($data));
            if ($chunk === false || $chunk === '') {
                break;
            }
            $data .= $chunk;
        }
        return $data;
    }
}
