package main

import (
	"bytes"
	"encoding/hex"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"sort"
)

// Tree entry modes, as git stores them.
const (
	ModeDirectory  = "40000"
	ModeFile       = "100644"
	ModeExecutable = "100755"
	ModeSymlink    = "120000"
	ModeSubmodule  = "160000"
)

// TreeEntry is one line of a tree object: a name, its mode and the hash of what it points to.
type TreeEntry struct {
	Mode string
	Name string
	Hash string
}

func (e TreeEntry) IsTree() bool { return e.Mode == ModeDirectory }

// Type is what ls-tree calls the object the entry points to.
func (e TreeEntry) Type() string {
	switch e.Mode {
	case ModeDirectory:
		return "tree"
	case ModeSubmodule:
		return "commit"
	default:
		return "blob"
	}
}

// ParseTree reads entries, which are "<mode> <name>\0<20 raw hash bytes>", back to back with no separators.
func ParseTree(content []byte) ([]TreeEntry, error) {
	var entries []TreeEntry
	for len(content) > 0 {
		space := bytes.IndexByte(content, ' ')
		nul := bytes.IndexByte(content, 0)
		if space < 0 || nul < space || nul+21 > len(content) {
			return nil, fmt.Errorf("malformed tree object")
		}
		entries = append(entries, TreeEntry{
			Mode: string(content[:space]),
			Name: string(content[space+1 : nul]),
			Hash: hex.EncodeToString(content[nul+1 : nul+21]),
		})
		content = content[nul+21:]
	}
	return entries, nil
}

func serializeTree(entries []TreeEntry) []byte {
	// Git sorts by name, but compares a directory as if its name ended in "/".
	// So "foo.txt" sorts before the directory "foo", because '.' comes before '/'.
	sortKey := func(e TreeEntry) string {
		if e.IsTree() {
			return e.Name + "/"
		}
		return e.Name
	}
	sort.Slice(entries, func(i, j int) bool { return sortKey(entries[i]) < sortKey(entries[j]) })

	var out bytes.Buffer
	for _, e := range entries {
		out.WriteString(e.Mode + " " + e.Name + "\x00")
		raw, _ := hex.DecodeString(e.Hash)
		out.Write(raw)
	}
	return out.Bytes()
}

// WriteTree snapshots a directory as a tree, writing blobs and subtrees as it
// goes. It returns "" for a directory with nothing to store: Git can't record
// empty directories.
func WriteTree(repo *Repository, directory string) (string, error) {
	children, err := os.ReadDir(directory)
	if err != nil {
		return "", err
	}
	var entries []TreeEntry
	for _, child := range children {
		name := child.Name()
		if name == ".git" {
			continue
		}
		path := filepath.Join(directory, name)
		info, err := child.Info()
		if err != nil {
			return "", err
		}
		switch {
		case info.Mode()&os.ModeSymlink != 0:
			target, err := os.Readlink(path)
			if err != nil {
				return "", err
			}
			hash, err := repo.Write("blob", []byte(filepath.ToSlash(target)))
			if err != nil {
				return "", err
			}
			entries = append(entries, TreeEntry{ModeSymlink, name, hash})
		case info.IsDir():
			subtree, err := WriteTree(repo, path)
			if err != nil {
				return "", err
			}
			if subtree != "" {
				entries = append(entries, TreeEntry{ModeDirectory, name, subtree})
			}
		default:
			content, err := os.ReadFile(path)
			if err != nil {
				return "", err
			}
			hash, err := repo.Write("blob", content)
			if err != nil {
				return "", err
			}
			mode := ModeFile
			// Windows has no execute bit, and git ignores it there too.
			if runtime.GOOS != "windows" && info.Mode().Perm()&0o100 != 0 {
				mode = ModeExecutable
			}
			entries = append(entries, TreeEntry{mode, name, hash})
		}
	}
	if len(entries) == 0 {
		return "", nil
	}
	return repo.Write("tree", serializeTree(entries))
}

// Checkout recreates a tree's files under a directory, and records each one
// for the index. Used by clone to check out the work tree.
func Checkout(repo *Repository, treeHash, directory, prefix string, checkedOut *[]IndexEntry) error {
	if err := os.MkdirAll(directory, 0o755); err != nil {
		return err
	}
	tree, err := repo.Read(treeHash)
	if err != nil {
		return err
	}
	entries, err := ParseTree(tree.Content)
	if err != nil {
		return err
	}
	for _, entry := range entries {
		target := filepath.Join(directory, entry.Name)
		path := prefix + entry.Name
		switch entry.Mode {
		case ModeDirectory:
			if err := Checkout(repo, entry.Hash, target, path+"/", checkedOut); err != nil {
				return err
			}
		case ModeSubmodule:
			// Submodules aren't fetched; leave an empty directory in their place.
			if err := os.MkdirAll(target, 0o755); err != nil {
				return err
			}
			*checkedOut = append(*checkedOut, IndexEntry{path, entry.Mode, entry.Hash, 0})
		default:
			blob, err := repo.Read(entry.Hash)
			if err != nil {
				return err
			}
			if entry.Mode == ModeSymlink {
				err = os.Symlink(string(blob.Content), target)
			} else {
				perm := os.FileMode(0o644)
				if entry.Mode == ModeExecutable {
					perm = 0o755
				}
				err = os.WriteFile(target, blob.Content, perm)
			}
			if err != nil {
				return err
			}
			*checkedOut = append(*checkedOut, IndexEntry{path, entry.Mode, entry.Hash, uint32(len(blob.Content))})
		}
	}
	return nil
}
