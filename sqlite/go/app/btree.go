package main

import (
	"errors"
	"fmt"
)

// rowVisitor is handed each row a scan finds.
type rowVisitor func(rowid int64, payload []byte) error

// bTree walks the b-trees that hold tables and indexes.
//
// Tables are b+trees keyed by rowid: the rows live in the leaves, and interior cells
// hold a child page plus the largest rowid in that child. Index entries live in
// interior cells as well as leaves, so a search has to look at both.
type bTree struct {
	database *database
}

func newBTree(d *database) *bTree {
	return &bTree{database: d}
}

// scanTable visits every row of a table, in rowid order. A WITHOUT ROWID table is an
// index b-tree instead, and its rows come in primary key order with a rowid of 0.
func (t *bTree) scanTable(rootPage int, visit rowVisitor) error {
	p, err := t.database.page(rootPage)
	if err != nil {
		return err
	}
	if p.isIndex() {
		return t.scanIndex(p, visit)
	}
	for i := 0; i < p.cellCount(); i++ {
		cell := p.cell(i)
		if p.isLeaf() {
			size := cell.varint()
			rowid := cell.varint()
			payload, err := t.readPayload(cell, size, true)
			if err != nil {
				return err
			}
			if err := visit(rowid, payload); err != nil {
				return err
			}
		} else if err := t.scanTable(cell.u32(), visit); err != nil {
			return err
		}
	}
	if !p.isLeaf() {
		return t.scanTable(p.rightMostPointer(), visit)
	}
	return nil
}

// scanIndex visits every entry of an index b-tree in order. Interior cells hold entries
// too, which sort after everything in their left child.
func (t *bTree) scanIndex(p *page, visit rowVisitor) error {
	for i := 0; i < p.cellCount(); i++ {
		cell := p.cell(i)
		if !p.isLeaf() {
			child, err := t.database.page(cell.u32())
			if err != nil {
				return err
			}
			if err := t.scanIndex(child, visit); err != nil {
				return err
			}
		}
		payload, err := t.readPayload(cell, cell.varint(), false)
		if err != nil {
			return err
		}
		if err := visit(0, payload); err != nil {
			return err
		}
	}
	if !p.isLeaf() {
		child, err := t.database.page(p.rightMostPointer())
		if err != nil {
			return err
		}
		return t.scanIndex(child, visit)
	}
	return nil
}

// countRows counts rows without decoding any of them. In an index b-tree (a WITHOUT
// ROWID table), interior cells are rows too.
func (t *bTree) countRows(rootPage int) (int64, error) {
	p, err := t.database.page(rootPage)
	if err != nil {
		return 0, err
	}
	if p.isLeaf() {
		return int64(p.cellCount()), nil
	}
	count, err := t.countRows(p.rightMostPointer())
	if err != nil {
		return 0, err
	}
	if p.isIndex() {
		count += int64(p.cellCount())
	}
	for i := 0; i < p.cellCount(); i++ {
		n, err := t.countRows(p.cell(i).u32())
		if err != nil {
			return 0, err
		}
		count += n
	}
	return count, nil
}

// findRow finds one row by rowid, or returns nil if there's no such row.
func (t *bTree) findRow(rootPage int, rowid int64) ([]byte, error) {
	p, err := t.database.page(rootPage)
	if err != nil {
		return nil, err
	}
	for !p.isLeaf() {
		// The row is under the first cell whose key is at least the rowid,
		// or under the right-most pointer if every key is smaller.
		child := p.rightMostPointer()
		low, high := 0, p.cellCount()-1
		for low <= high {
			middle := (low + high) / 2
			cell := p.cell(middle)
			leftChild := cell.u32()
			if cell.varint() >= rowid {
				child = leftChild
				high = middle - 1
			} else {
				low = middle + 1
			}
		}
		if p, err = t.database.page(child); err != nil {
			return nil, err
		}
	}

	low, high := 0, p.cellCount()-1
	for low <= high {
		middle := (low + high) / 2
		cell := p.cell(middle)
		size := cell.varint()
		key := cell.varint()
		if key == rowid {
			return t.readPayload(cell, size, true)
		} else if key < rowid {
			low = middle + 1
		} else {
			high = middle - 1
		}
	}
	return nil, nil
}

// searchIndex hands over every index entry whose first column equals key, decoded and as
// its raw record. Entries are sorted, so whole subtrees that are all too small or all too
// big get skipped without being read.
func (t *bTree) searchIndex(rootPage int, key any, found func(entry []any, payload []byte) error) error {
	p, err := t.database.page(rootPage)
	if err != nil {
		return err
	}
	for i := 0; i < p.cellCount(); i++ {
		cell := p.cell(i)
		leftChild := 0
		if !p.isLeaf() {
			leftChild = cell.u32()
		}
		size := cell.varint()
		payload, err := t.readPayload(cell, size, false)
		if err != nil {
			return err
		}
		entry, err := decodeRecord(payload, t.database.textEncoding)
		if err != nil {
			return err
		}
		if len(entry) == 0 {
			return errors.New("index entry is empty")
		}
		comparison := compareValues(entry[0], key)
		if comparison < 0 {
			continue // this entry, and everything to its left, is too small
		}
		if !p.isLeaf() {
			if err := t.searchIndex(leftChild, key, found); err != nil {
				return err
			}
		}
		if comparison > 0 {
			return nil // everything from here on is too big
		}
		if err := found(entry, payload); err != nil {
			return err
		}
	}
	if !p.isLeaf() {
		return t.searchIndex(p.rightMostPointer(), key, found)
	}
	return nil
}

// readPayload reads a cell's payload. A payload too big for its page keeps only its first
// part here. The rest goes in a chain of overflow pages, each of which starts with the
// number of the next one. Sizes and page numbers come from the file, so they're all
// checked: a damaged page gives an error, not a crash.
func (t *bTree) readPayload(cell *cursor, size int64, tableLeaf bool) ([]byte, error) {
	usable := t.database.usableSize
	maxLocal := (usable-12)*64/255 - 23
	if tableLeaf {
		maxLocal = usable - 35
	}
	room := int64(len(cell.data) - cell.position)
	if size < 0 || cell.position > len(cell.data) {
		return nil, errMalformed
	}
	if size <= int64(maxLocal) {
		if size > room {
			return nil, errMalformed
		}
		return cell.take(int(size)), nil
	}

	// How much stays on the page comes from this formula in the file format docs.
	minLocal := (usable-12)*32/255 - 23
	local := minLocal + int((size-int64(minLocal))%int64(usable-4))
	if local > maxLocal {
		local = minLocal
	}
	if int64(local)+4 > room {
		return nil, errMalformed
	}
	// A payload can't need more overflow pages than the file has.
	pages := t.database.pageCount()
	if size-int64(local) > int64(pages)*int64(usable-4) {
		return nil, errMalformed
	}

	payload := make([]byte, size)
	filled := copy(payload, cell.data[cell.position:cell.position+local])
	overflowPage := (&cursor{cell.data, cell.position + local}).u32()
	for filled < len(payload) {
		if overflowPage < 1 || overflowPage > pages {
			return nil, fmt.Errorf("%w (overflow page %d)", errMalformed, overflowPage)
		}
		overflow, err := t.database.page(overflowPage)
		if err != nil {
			return nil, err
		}
		if len(overflow.data) < usable {
			return nil, errMalformed
		}
		overflowPage = (&cursor{overflow.data, 0}).u32()
		chunk := min(len(payload)-filled, usable-4)
		filled += copy(payload[filled:], overflow.data[4:4+chunk])
	}
	return payload, nil
}

var errMalformed = errors.New("database disk image is malformed")
