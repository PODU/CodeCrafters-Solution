package main

import (
	"bytes"
	"crypto/sha1"
	"encoding/binary"
	"encoding/hex"
	"os"
	"path/filepath"
	"sort"
	"strconv"
)

// IndexEntry is one checked-out file, as recorded in .git/index.
type IndexEntry struct {
	Path string // with "/" separators, relative to the work tree
	Mode string
	Hash string
	Size uint32
}

// WriteIndex writes .git/index, the staging area, after a checkout. Without
// it, real git thinks every file was deleted.
// Format: https://git-scm.com/docs/index-format (version 2).
func WriteIndex(repo *Repository, entries []IndexEntry) error {
	sort.Slice(entries, func(i, j int) bool { return entries[i].Path < entries[j].Path })

	var out bytes.Buffer
	out.WriteString("DIRC")
	binary.Write(&out, binary.BigEndian, uint32(2))
	binary.Write(&out, binary.BigEndian, uint32(len(entries)))
	for _, e := range entries {
		mode, err := strconv.ParseUint(e.Mode, 8, 32)
		if err != nil {
			return err
		}
		hash, err := hex.DecodeString(e.Hash)
		if err != nil {
			return err
		}
		// ctime, mtime, device, inode are left at zero. Git sees the stat data
		// doesn't match, checks the contents instead, and fills it in.
		out.Write(make([]byte, 24))
		binary.Write(&out, binary.BigEndian, []uint32{uint32(mode), 0, 0, e.Size}) // mode, uid, gid, size
		out.Write(hash)
		binary.Write(&out, binary.BigEndian, uint16(min(len(e.Path), 0xFFF)))
		out.WriteString(e.Path)
		// Each entry is NUL-padded to a multiple of 8 bytes, with at least one NUL.
		out.Write(make([]byte, 8-(62+len(e.Path))%8))
	}
	sum := sha1.Sum(out.Bytes()) // the file ends with a checksum of everything before it
	out.Write(sum[:])
	return os.WriteFile(filepath.Join(repo.GitDir, "index"), out.Bytes(), 0o644)
}
