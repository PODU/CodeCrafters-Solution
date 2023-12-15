package main

import (
	"bytes"
	"fmt"
	"strings"
	"time"
)

const author = "CodeCrafters Go <go@codecrafters.io>"

// CommitTree writes a commit object, which is plain text: headers, a blank
// line, then the message.
func CommitTree(repo *Repository, tree string, parents []string, message string) (string, error) {
	when := timestamp(time.Now())
	var text strings.Builder
	fmt.Fprintf(&text, "tree %s\n", tree)
	for _, parent := range parents {
		fmt.Fprintf(&text, "parent %s\n", parent)
	}
	fmt.Fprintf(&text, "author %s %s\n", author, when)
	fmt.Fprintf(&text, "committer %s %s\n", author, when)
	text.WriteString("\n" + message)
	if !strings.HasSuffix(text.String(), "\n") {
		text.WriteString("\n") // git always ends the message with a newline
	}
	return repo.Write("commit", []byte(text.String()))
}

// TreeOf is the tree a commit points to, from its first line: "tree <hash>".
func TreeOf(repo *Repository, commitHash string) (string, error) {
	commit, err := repo.Read(commitHash)
	if err != nil {
		return "", err
	}
	if commit.Type != "commit" {
		return "", fmt.Errorf("%s is a %s, not a commit", commitHash, commit.Type)
	}
	firstLine, _, _ := bytes.Cut(commit.Content, []byte("\n"))
	tree, ok := strings.CutPrefix(string(firstLine), "tree ")
	if !ok {
		return "", fmt.Errorf("commit %s has no tree", commitHash)
	}
	return strings.TrimSpace(tree), nil
}

// timestamp is seconds since the epoch and the UTC offset, like "1700000000 +0530".
func timestamp(now time.Time) string {
	_, offset := now.Zone()
	sign := '+'
	if offset < 0 {
		sign = '-'
		offset = -offset
	}
	minutes := offset / 60
	return fmt.Sprintf("%d %c%02d%02d", now.Unix(), sign, minutes/60, minutes%60)
}
