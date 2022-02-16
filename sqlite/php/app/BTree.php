<?php

declare(strict_types=1);

/**
 * Walks the b-trees that hold tables and indexes.
 *
 * Tables are b+trees keyed by rowid: the rows live in the leaves, and interior
 * cells hold a child page plus the largest rowid in that child. Index entries
 * live in interior cells as well as leaves, so a search has to look at both.
 */
final class BTree
{
    public function __construct(private readonly Database $database)
    {
    }

    /**
     * Visits every row of a table, in rowid order.
     *
     * @param callable(int $rowid, string $payload): void $visitor
     */
    public function scanTable(int $rootPage, callable $visitor): void
    {
        $page = $this->database->page($rootPage);
        $cellCount = $page->cellCount();
        for ($i = 0; $i < $cellCount; $i++) {
            $cell = $page->cell($i);
            if ($page->isLeaf()) {
                $size = $cell->varint();
                $rowid = $cell->varint();
                $visitor($rowid, $this->readPayload($cell, $size, true));
            } else {
                $this->scanTable($cell->u32(), $visitor);
            }
        }
        if (!$page->isLeaf()) {
            $this->scanTable($page->rightMostPointer(), $visitor);
        }
    }

    /**
     * Visits every entry of an index b-tree, in order. A WITHOUT ROWID table
     * is stored this way, with its rows as the entries.
     *
     * @param callable(string $payload): void $visitor
     */
    public function scanIndex(int $rootPage, callable $visitor): void
    {
        $page = $this->database->page($rootPage);
        $cellCount = $page->cellCount();
        for ($i = 0; $i < $cellCount; $i++) {
            $cell = $page->cell($i);
            if (!$page->isLeaf()) {
                $this->scanIndex($cell->u32(), $visitor); // the entries smaller than this one
            }
            $size = $cell->varint();
            $visitor($this->readPayload($cell, $size, false));
        }
        if (!$page->isLeaf()) {
            $this->scanIndex($page->rightMostPointer(), $visitor);
        }
    }

    /** Counts rows (or index entries) without decoding any of them. */
    public function countRows(int $rootPage): int
    {
        $page = $this->database->page($rootPage);
        if ($page->isLeaf()) {
            return $page->cellCount();
        }
        $count = $this->countRows($page->rightMostPointer());
        $cellCount = $page->cellCount();
        if ($page->type() === Page::INTERIOR_INDEX) {
            $count += $cellCount; // unlike a table's, an index's interior cells are entries too
        }
        for ($i = 0; $i < $cellCount; $i++) {
            $count += $this->countRows($page->cell($i)->u32());
        }
        return $count;
    }

    public function findRow(int $rootPage, int $rowid): ?string
    {
        $page = $this->database->page($rootPage);
        while (!$page->isLeaf()) {
            // The row is under the first cell whose key is at least the rowid,
            // or under the right-most pointer if every key is smaller.
            $child = $page->rightMostPointer();
            $low = 0;
            $high = $page->cellCount() - 1;
            while ($low <= $high) {
                $middle = ($low + $high) >> 1;
                $cell = $page->cell($middle);
                $leftChild = $cell->u32();
                if ($cell->varint() >= $rowid) {
                    $child = $leftChild;
                    $high = $middle - 1;
                } else {
                    $low = $middle + 1;
                }
            }
            $page = $this->database->page($child);
        }

        $low = 0;
        $high = $page->cellCount() - 1;
        while ($low <= $high) {
            $middle = ($low + $high) >> 1;
            $cell = $page->cell($middle);
            $size = $cell->varint();
            $key = $cell->varint();
            if ($key === $rowid) {
                return $this->readPayload($cell, $size, true);
            } elseif ($key < $rowid) {
                $low = $middle + 1;
            } else {
                $high = $middle - 1;
            }
        }
        return null;
    }

    /**
     * Hands over the rowid of every index entry whose first column equals $key.
     * Entries are sorted, so whole subtrees that are all too small or all too
     * big get skipped without being read.
     *
     * @param callable(int $rowid): void $rowids
     */
    public function searchIndex(int $rootPage, mixed $key, callable $rowids): void
    {
        $page = $this->database->page($rootPage);
        $cellCount = $page->cellCount();
        for ($i = 0; $i < $cellCount; $i++) {
            $cell = $page->cell($i);
            $leftChild = $page->isLeaf() ? 0 : $cell->u32();
            $size = $cell->varint();
            $entry = Records::decode($this->readPayload($cell, $size, false), $this->database->textEncoding);
            $comparison = Values::compare($entry[0], $key);
            if ($comparison < 0) {
                continue; // this entry, and everything to its left, is too small
            }
            if (!$page->isLeaf()) {
                $this->searchIndex($leftChild, $key, $rowids);
            }
            if ($comparison > 0) {
                return; // everything from here on is too big
            }
            $rowids($entry[count($entry) - 1]); // the last column of an index entry is the rowid
        }
        if (!$page->isLeaf()) {
            $this->searchIndex($page->rightMostPointer(), $key, $rowids);
        }
    }

    /**
     * Reads a cell's payload. A payload too big for its page keeps only its
     * first part here. The rest goes in a chain of overflow pages, each of
     * which starts with the number of the next one.
     */
    private function readPayload(Cursor $cell, int $size, bool $tableLeaf): string
    {
        $usable = $this->database->usableSize;
        $maxLocal = $tableLeaf ? $usable - 35 : intdiv(($usable - 12) * 64, 255) - 23;
        if ($size <= $maxLocal) {
            return $cell->take($size);
        }

        // How much stays on the page comes from this formula in the file format docs.
        $minLocal = intdiv(($usable - 12) * 32, 255) - 23;
        $local = $minLocal + ($size - $minLocal) % ($usable - 4);
        if ($local > $maxLocal) {
            $local = $minLocal;
        }

        $payload = substr($cell->data, $cell->position, $local);
        $overflowPage = (new Cursor($cell->data, $cell->position + $local))->u32();
        while (strlen($payload) < $size) {
            $overflow = $this->database->page($overflowPage);
            $overflowPage = (new Cursor($overflow->data, 0))->u32();
            $payload .= substr($overflow->data, 4, min($size - strlen($payload), $usable - 4));
        }
        return $payload;
    }
}
