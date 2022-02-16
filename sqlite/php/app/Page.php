<?php

declare(strict_types=1);

/**
 * One b-tree page. The page header comes first, then an array of 2-byte
 * pointers to the cells, which live at the far end of the page.
 * Page 1 is special: the 100-byte file header sits in front of its page header.
 */
final class Page
{
    public const INTERIOR_INDEX = 0x02;
    public const INTERIOR_TABLE = 0x05;
    public const LEAF_INDEX = 0x0A;
    public const LEAF_TABLE = 0x0D;

    private readonly int $header;

    public function __construct(public readonly int $number, public readonly string $data)
    {
        $this->header = $number === 1 ? 100 : 0;
    }

    public function type(): int
    {
        return ord($this->data[$this->header]);
    }

    public function isLeaf(): bool
    {
        $type = $this->type();
        return $type === self::LEAF_TABLE || $type === self::LEAF_INDEX;
    }

    public function cellCount(): int
    {
        return (new Cursor($this->data, $this->header + 3))->u16();
    }

    /** Interior pages point at one more child than they have cells: the right-most one. */
    public function rightMostPointer(): int
    {
        return (new Cursor($this->data, $this->header + 8))->u32();
    }

    /** Where cell $i starts, counted from the start of the page (even on page 1). */
    public function cellOffset(int $i): int
    {
        $headerSize = $this->isLeaf() ? 8 : 12;
        return (new Cursor($this->data, $this->header + $headerSize + 2 * $i))->u16();
    }

    public function cell(int $i): Cursor
    {
        return new Cursor($this->data, $this->cellOffset($i));
    }
}
