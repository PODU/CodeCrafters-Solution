package main

import (
	"bytes"
	"compress/zlib"
	"crypto/sha1"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strconv"
)

// Object is a git object: its type ("blob", "tree", "commit" or "tag") and its content.
type Object struct {
	Type    string
	Content []byte
}

// Repository is the .git directory, and the object database inside it. Every
// object is stored as its own zlib-compressed file, named after the SHA-1 of
// "<type> <size>\0<content>".
type Repository struct {
	WorkTree string
	GitDir   string
}

func NewRepository(workTree string) *Repository {
	return &Repository{WorkTree: workTree, GitDir: filepath.Join(workTree, ".git")}
}

func (r *Repository) Init(branch string) error {
	for _, dir := range []string{"objects", "refs/heads", "refs/tags"} {
		if err := os.MkdirAll(filepath.Join(r.GitDir, dir), 0o755); err != nil {
			return err
		}
	}
	return os.WriteFile(filepath.Join(r.GitDir, "HEAD"), []byte("ref: refs/heads/"+branch+"\n"), 0o644)
}

func withHeader(objectType string, content []byte) []byte {
	header := objectType + " " + strconv.Itoa(len(content)) + "\x00"
	return append([]byte(header), content...)
}

// HashObject is the hash an object would get, without storing it.
func HashObject(objectType string, content []byte) string {
	sum := sha1.Sum(withHeader(objectType, content))
	return hex.EncodeToString(sum[:])
}

// Write stores an object, if it isn't already there, and returns its hash in hex.
func (r *Repository) Write(objectType string, content []byte) (string, error) {
	stored := withHeader(objectType, content)
	sum := sha1.Sum(stored)
	hash := hex.EncodeToString(sum[:])
	path := r.objectPath(hash)
	if _, err := os.Stat(path); err == nil {
		return hash, nil
	}

	var compressed bytes.Buffer
	w := zlib.NewWriter(&compressed)
	if _, err := w.Write(stored); err != nil {
		return "", err
	}
	if err := w.Close(); err != nil {
		return "", err
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return "", err
	}
	// Write somewhere else first and move it into place, so a crash can't leave half an object behind.
	tmp, err := os.CreateTemp(filepath.Dir(path), "tmp_obj_")
	if err != nil {
		return "", err
	}
	_, err = tmp.Write(compressed.Bytes())
	if closeErr := tmp.Close(); err == nil {
		err = closeErr
	}
	if err == nil {
		err = os.Rename(tmp.Name(), path)
	}
	if err != nil {
		os.Remove(tmp.Name())
		return "", err
	}
	return hash, nil
}

func (r *Repository) Read(hash string) (Object, error) {
	if len(hash) < 3 {
		return Object{}, fmt.Errorf("Not a valid object name %s", hash)
	}
	data, err := os.ReadFile(r.objectPath(hash))
	if errors.Is(err, os.ErrNotExist) {
		return Object{}, fmt.Errorf("Not a valid object name %s", hash)
	}
	if err != nil {
		return Object{}, err
	}
	reader, err := zlib.NewReader(bytes.NewReader(data))
	if err != nil {
		return Object{}, fmt.Errorf("object %s is corrupt: %w", hash, err)
	}
	stored, err := io.ReadAll(reader)
	if err != nil {
		return Object{}, fmt.Errorf("object %s is corrupt: %w", hash, err)
	}
	header, content, found := bytes.Cut(stored, []byte{0})
	objectType, _, _ := bytes.Cut(header, []byte{' '})
	if !found {
		return Object{}, fmt.Errorf("object %s has no header", hash)
	}
	return Object{Type: string(objectType), Content: content}, nil
}

func (r *Repository) WriteRef(name, hash string) error {
	ref := filepath.Join(r.GitDir, filepath.FromSlash(name))
	if err := os.MkdirAll(filepath.Dir(ref), 0o755); err != nil {
		return err
	}
	return os.WriteFile(ref, []byte(hash+"\n"), 0o644)
}

func (r *Repository) objectPath(hash string) string {
	// The first two hex digits become a directory, so no one directory ends up with millions of files.
	return filepath.Join(r.GitDir, "objects", hash[:2], hash[2:])
}
