package main

import (
	"bytes"
	"container/list"
	"errors"
	"fmt"
	"io"
	"os"
)

// Text encodings, as numbered in the file header.
const (
	utf8Encoding    = 1
	utf16leEncoding = 2
	utf16beEncoding = 3
)

const cacheSize = 256

var magic = []byte("SQLite format 3\x00")

// schemaEntry is a row of sqlite_schema: one table, index, view or trigger.
// sql is "" for the indexes SQLite makes itself.
type schemaEntry struct {
	entryType string
	name      string
	tableName string
	rootPage  int
	sql       string
}

// database is a SQLite database file, opened read-only. See https://www.sqlite.org/fileformat.html
type database struct {
	pageSize int
	// usableSize is the page size minus the bytes some extensions reserve at the end of each page.
	usableSize   int
	textEncoding int

	file     *os.File
	fileSize int64
	// Lookups by rowid keep coming back to the same few interior pages, so keep the
	// most recently used pages around. The front of order is the most recent.
	order *list.List
	cache map[int]*list.Element
}

func openDatabase(path string) (*database, error) {
	file, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	header := make([]byte, 100)
	if _, err := file.ReadAt(header, 0); err != nil || !bytes.Equal(header[:len(magic)], magic) {
		file.Close()
		return nil, errors.New("file is not a database")
	}

	pageSize := (&cursor{header, 16}).u16()
	if pageSize == 1 {
		pageSize = 65536 // 65536 doesn't fit in two bytes, so it's stored as 1
	}
	usableSize := pageSize - int(header[20])
	if pageSize < 512 || pageSize&(pageSize-1) != 0 || usableSize < 480 {
		file.Close()
		return nil, errMalformed
	}
	info, err := file.Stat()
	if err != nil {
		file.Close()
		return nil, err
	}
	textEncoding := (&cursor{header, 56}).u32()
	if textEncoding != utf16leEncoding && textEncoding != utf16beEncoding {
		textEncoding = utf8Encoding
	}
	return &database{
		pageSize:     pageSize,
		usableSize:   usableSize,
		textEncoding: textEncoding,
		file:         file,
		fileSize:     info.Size(),
		order:        list.New(),
		cache:        make(map[int]*list.Element),
	}, nil
}

// pageCount is how many whole pages the file holds.
func (d *database) pageCount() int {
	return int(d.fileSize / int64(d.pageSize))
}

// page loads a page, numbered from 1.
func (d *database) page(number int) (*page, error) {
	if element, ok := d.cache[number]; ok {
		d.order.MoveToFront(element)
		return element.Value.(*page), nil
	}
	if number < 1 {
		return nil, fmt.Errorf("%w (page %d)", errMalformed, number)
	}
	data := make([]byte, d.pageSize)
	start := int64(number-1) * int64(d.pageSize)
	if _, err := d.file.ReadAt(data, start); err != nil {
		if errors.Is(err, io.EOF) {
			return nil, fmt.Errorf("page %d is past the end of the file", number)
		}
		return nil, err
	}
	p := newPage(number, data)
	d.cache[number] = d.order.PushFront(p)
	if d.order.Len() > cacheSize {
		oldest := d.order.Back()
		d.order.Remove(oldest)
		delete(d.cache, oldest.Value.(*page).number)
	}
	return p, nil
}

// schema reads sqlite_schema, which is an ordinary table whose b-tree is rooted at page 1.
func (d *database) schema() ([]schemaEntry, error) {
	var entries []schemaEntry
	err := newBTree(d).scanTable(1, func(rowid int64, payload []byte) error {
		row, err := decodeRecord(payload, d.textEncoding)
		if err != nil {
			return err
		}
		text := func(i int) string {
			if i < len(row) {
				if s, ok := row[i].(string); ok {
					return s
				}
			}
			return ""
		}
		rootPage := 0
		if len(row) > 3 {
			if n, ok := row[3].(int64); ok {
				rootPage = int(n)
			}
		}
		entries = append(entries, schemaEntry{text(0), text(1), text(2), rootPage, text(4)})
		return nil
	})
	return entries, err
}

func (d *database) close() error {
	return d.file.Close()
}
