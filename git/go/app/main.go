package main

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
)

// Usage: your_program.sh <command> <arg1> <arg2> ...
func main() {
	if len(os.Args) < 2 {
		fmt.Fprintln(os.Stderr, "usage: ./your_program.sh <command> [<args>]")
		os.Exit(1)
	}
	if err := run(os.Args[1], os.Args[2:]); err != nil {
		fmt.Fprintf(os.Stderr, "fatal: %s\n", err)
		os.Exit(128) // what git itself exits with on fatal errors
	}
}

var errUsage = errors.New("missing arguments")

func run(command string, args []string) error {
	cwd, err := os.Getwd()
	if err != nil {
		return err
	}
	repo := NewRepository(cwd)

	switch command {
	case "init":
		if err := repo.Init("main"); err != nil {
			return err
		}
		fmt.Println("Initialized git directory")
	case "cat-file":
		if len(args) < 2 {
			return errUsage
		}
		return catFile(repo, args[0], args[1])
	case "hash-object":
		if len(args) < 1 {
			return errUsage
		}
		content, err := os.ReadFile(args[len(args)-1])
		if err != nil {
			return err
		}
		hash := HashObject("blob", content)
		if args[0] == "-w" {
			if hash, err = repo.Write("blob", content); err != nil {
				return err
			}
		}
		fmt.Println(hash)
	case "ls-tree":
		if len(args) < 1 {
			return errUsage
		}
		tree, err := repo.Read(args[len(args)-1])
		if err != nil {
			return err
		}
		if tree.Type != "tree" {
			return errors.New("not a tree object")
		}
		return printTree(tree, args[0] == "--name-only")
	case "write-tree":
		hash, err := WriteTree(repo, repo.WorkTree)
		if err != nil {
			return err
		}
		if hash == "" {
			// An empty work tree still has a tree: the empty one, as in git.
			if hash, err = repo.Write("tree", nil); err != nil {
				return err
			}
		}
		fmt.Println(hash)
	case "commit-tree":
		return commitTree(repo, args)
	case "clone":
		if len(args) < 1 {
			return errUsage
		}
		target := DefaultDirectoryFor(args[0])
		if len(args) > 1 {
			target = args[1]
		}
		target, err := filepath.Abs(target)
		if err != nil {
			return err
		}
		return Clone(args[0], target)
	default:
		fmt.Fprintf(os.Stderr, "Unknown command: %s\n", command)
		os.Exit(1)
	}
	return nil
}

func catFile(repo *Repository, flag, hash string) error {
	object, err := repo.Read(hash)
	if err != nil {
		return err
	}
	switch flag {
	case "-t":
		fmt.Println(object.Type)
	case "-s":
		fmt.Println(len(object.Content))
	case "-p":
		if object.Type == "tree" {
			return printTree(object, false)
		}
		// No newline of our own: blob contents come out exactly as stored.
		_, err := os.Stdout.Write(object.Content)
		return err
	default:
		return fmt.Errorf("unknown cat-file option %s", flag)
	}
	return nil
}

func printTree(tree Object, namesOnly bool) error {
	entries, err := ParseTree(tree.Content)
	if err != nil {
		return err
	}
	var out strings.Builder
	for _, e := range entries {
		if namesOnly {
			out.WriteString(e.Name + "\n")
		} else {
			// The stored mode for a directory is 40000, but ls-tree pads it to six digits.
			fmt.Fprintf(&out, "%06s %s %s\t%s\n", e.Mode, e.Type(), e.Hash, e.Name)
		}
	}
	_, err = os.Stdout.WriteString(out.String())
	return err
}

// commitTree handles: commit-tree <tree> [-p <parent>]... -m <message>
func commitTree(repo *Repository, args []string) error {
	if len(args) < 1 {
		return errUsage
	}
	var parents, messages []string
	for i := 1; i < len(args); i++ {
		switch args[i] {
		case "-p", "-m":
			if i+1 >= len(args) {
				return fmt.Errorf("%s needs a value", args[i])
			}
			if args[i] == "-p" {
				parents = append(parents, args[i+1])
			} else {
				messages = append(messages, args[i+1])
			}
			i++
		}
	}
	// Several -m flags become separate paragraphs, the way git does it.
	hash, err := CommitTree(repo, args[0], parents, strings.Join(messages, "\n\n"))
	if err != nil {
		return err
	}
	fmt.Println(hash)
	return nil
}
