package main

import (
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
)

var builtinNames = map[string]bool{
	"cd": true, "complete": true, "declare": true, "echo": true, "exit": true,
	"history": true, "jobs": true, "pwd": true, "type": true,
}

// exitRequest is panicked by the exit builtin and recovered by the main loop.
type exitRequest struct{ status int }

func pathDirs() []string { return filepath.SplitList(os.Getenv("PATH")) }

func findExecutable(name string) (string, bool) {
	for _, dir := range pathDirs() {
		if dir == "" {
			continue
		}
		path := filepath.Join(dir, name)
		if isExecutableFile(path) {
			return path, true
		}
	}
	return "", false
}

func executablesStartingWith(prefix string) []string {
	var names []string
	for _, dir := range pathDirs() {
		entries, err := os.ReadDir(dir)
		if err != nil {
			continue // PATH often lists directories that don't exist
		}
		for _, entry := range entries {
			if strings.HasPrefix(entry.Name(), prefix) && isExecutableFile(filepath.Join(dir, entry.Name())) {
				names = append(names, entry.Name())
			}
		}
	}
	return names
}

func isExecutableFile(path string) bool {
	info, err := os.Stat(path)
	return err == nil && info.Mode().IsRegular() && hasExecBit(info)
}

// locate says where running name would land: a PATH search, unless it contains a slash.
func (sh *Shell) locate(name string) (string, bool) {
	if !strings.Contains(name, "/") {
		return findExecutable(name)
	}
	path := sh.resolve(name)
	return path, isExecutableFile(path)
}

func (sh *Shell) runBuiltin(argv []string, out, errOut io.Writer) {
	args := argv[1:]
	switch argv[0] {
	case "echo":
		fmt.Fprintln(out, strings.Join(args, " "))
	case "exit":
		panic(exitRequest{exitStatus(args)})
	case "pwd":
		fmt.Fprintln(out, sh.cwd)
	case "cd":
		sh.cd(args, errOut)
	case "type":
		sh.typeBuiltin(args, out, errOut)
	case "history":
		sh.historyBuiltin(args, out, errOut)
	case "jobs":
		sh.jobs.report(out, true)
	case "complete":
		sh.complete(args, out, errOut)
	case "declare":
		sh.declare(args, out, errOut)
	}
}

func exitStatus(args []string) int {
	if len(args) == 0 {
		return 0
	}
	n, err := strconv.Atoi(args[0])
	if err != nil {
		return 2
	}
	return n
}

func (sh *Shell) typeBuiltin(names []string, out, errOut io.Writer) {
	for _, name := range names {
		if builtinNames[name] {
			fmt.Fprintf(out, "%s is a shell builtin\n", name)
		} else if location, ok := sh.locate(name); ok {
			fmt.Fprintf(out, "%s is %s\n", name, location)
		} else {
			fmt.Fprintf(errOut, "%s: not found\n", name)
		}
	}
}

func (sh *Shell) cd(args []string, errOut io.Writer) {
	var target string
	if len(args) > 0 {
		target = args[0]
	} else if home, ok := sh.variable("HOME"); ok {
		target = home
	} else {
		fmt.Fprintln(errOut, "cd: HOME not set")
		return
	}
	// Clean rather than EvalSymlinks, so pwd shows the path the user went through.
	dir := filepath.Clean(sh.resolve(target))
	info, err := os.Stat(dir)
	switch {
	case err == nil && info.IsDir():
		sh.cwd = dir
		_ = os.Chdir(dir)
	case err == nil:
		fmt.Fprintf(errOut, "cd: %s: Not a directory\n", target)
	default:
		fmt.Fprintf(errOut, "cd: %s: No such file or directory\n", target)
	}
}

func (sh *Shell) historyBuiltin(args []string, out, errOut io.Writer) {
	h := sh.history
	if len(args) == 0 {
		h.print(out, len(h.entries))
		return
	}
	option := args[0]
	switch option {
	case "-r", "-w", "-a":
		file := os.Getenv("HISTFILE")
		if len(args) > 1 {
			file = args[1]
		}
		if file == "" {
			fmt.Fprintf(errOut, "history: %s: needs a file name\n", option)
			return
		}
		path := sh.resolve(file)
		var err error
		switch option {
		case "-r":
			err = h.readFrom(path)
		case "-w":
			err = h.writeTo(path)
		default:
			err = h.appendUnsavedTo(path)
		}
		if errors.Is(err, fs.ErrNotExist) {
			fmt.Fprintf(errOut, "history: %s: No such file or directory\n", file)
		} else if err != nil {
			fmt.Fprintf(errOut, "history: %s: %v\n", file, err)
		}
	case "-c":
		h.clear()
	default:
		n, err := strconv.ParseUint(option, 10, 31)
		if err != nil {
			fmt.Fprintf(errOut, "history: %s: numeric argument required\n", option)
			return
		}
		h.print(out, int(n))
	}
}

func (sh *Shell) complete(args []string, out, errOut io.Writer) {
	scripts := sh.completionScripts
	option := "-p"
	var names []string
	if len(args) > 0 {
		option, names = args[0], args[1:]
	}
	switch option {
	case "-C":
		if len(names) < 2 {
			fmt.Fprintln(errOut, "complete: usage: complete -C script name [name ...]")
			return
		}
		for _, name := range names[1:] {
			scripts[name] = names[0]
		}
	case "-r":
		if len(names) == 0 {
			clear(scripts)
		}
		for _, name := range names {
			delete(scripts, name)
		}
	case "-p":
		if len(names) == 0 {
			names = sortedKeys(scripts)
		}
		for _, name := range names {
			if script, ok := scripts[name]; ok {
				fmt.Fprintf(out, "complete -C '%s' %s\n", script, name)
			} else {
				fmt.Fprintf(errOut, "complete: %s: no completion specification\n", name)
			}
		}
	default:
		fmt.Fprintf(errOut, "complete: %s: invalid option\n", option)
	}
}

func (sh *Shell) declare(args []string, out, errOut io.Writer) {
	switch {
	case len(args) == 0 || (len(args) == 1 && args[0] == "-p"):
		for _, name := range sortedKeys(sh.variables) {
			sh.describeVariable(name, out, errOut)
		}
	case args[0] == "-p":
		for _, name := range args[1:] {
			sh.describeVariable(name, out, errOut)
		}
	default:
		for _, arg := range args {
			name, value, hasValue := strings.Cut(arg, "=")
			if !isValidName(name) {
				fmt.Fprintf(errOut, "declare: `%s': not a valid identifier\n", arg)
			} else if hasValue {
				sh.variables[name] = &value
			} else if _, exists := sh.variables[name]; !exists {
				sh.variables[name] = nil // declared, but with no value yet
			}
		}
	}
}

func (sh *Shell) describeVariable(name string, out, errOut io.Writer) {
	if value, ok := sh.variables[name]; ok {
		if value == nil {
			fmt.Fprintf(out, "declare -- %s\n", name)
		} else {
			fmt.Fprintf(out, "declare -- %s=\"%s\"\n", name, escapeForDoubleQuotes(*value))
		}
	} else if value, ok := os.LookupEnv(name); ok {
		fmt.Fprintf(out, "declare -x %s=\"%s\"\n", name, escapeForDoubleQuotes(value))
	} else {
		fmt.Fprintf(errOut, "declare: %s: not found\n", name)
	}
}

func escapeForDoubleQuotes(value string) string {
	var b strings.Builder
	for _, c := range value {
		if strings.ContainsRune("\\\"$`", c) {
			b.WriteByte('\\')
		}
		b.WriteRune(c)
	}
	return b.String()
}

func sortedKeys[V any](m map[string]V) []string {
	keys := make([]string, 0, len(m))
	for k := range m {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	return keys
}
