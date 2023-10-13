package main

import (
	"bufio"
	"log"
	"os"
	"path/filepath"
	"strings"
)

// aof is the append-only file: every write, in the same format clients send
// it, so it can be replayed after a restart. A manifest next to it says which
// file is the one currently being written to.
type aof struct {
	file           *os.File
	syncEveryWrite bool
}

// openAOF sets up the directory, manifest and file if they're missing, and
// replays whatever is already there.
func openAOF(cfg *config, replay func([]string)) (*aof, error) {
	dir, _ := cfg.get("dir")
	dirName, _ := cfg.get("appenddirname")
	baseName, _ := cfg.get("appendfilename")
	directory := filepath.Join(dir, dirName)
	manifest := filepath.Join(directory, baseName+".manifest")

	var fileName string
	if _, err := os.Stat(manifest); err == nil {
		fileName, err = incrementalFileIn(manifest, baseName)
		if err != nil {
			return nil, err
		}
	} else {
		if err := os.MkdirAll(directory, 0o755); err != nil {
			return nil, err
		}
		fileName = baseName + ".1.incr.aof"
		if err := os.WriteFile(filepath.Join(directory, fileName), nil, 0o644); err != nil {
			return nil, err
		}
		if err := os.WriteFile(manifest, []byte("file "+fileName+" seq 1 type i\n"), 0o644); err != nil {
			return nil, err
		}
	}

	path := filepath.Join(directory, fileName)
	if err := replayFrom(path, replay); err != nil {
		return nil, err
	}
	file, err := os.OpenFile(path, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o644)
	if err != nil {
		return nil, err
	}
	appendfsync, _ := cfg.get("appendfsync")
	return &aof{file: file, syncEveryWrite: strings.EqualFold(appendfsync, "always")}, nil
}

func (a *aof) append(command []string) {
	if _, err := a.file.Write(bulkArray(command)); err != nil {
		log.Printf("couldn't write to the append-only file: %v", err)
		return
	}
	if a.syncEveryWrite {
		// "always" means it must be on disk before the client hears back.
		if err := a.file.Sync(); err != nil {
			log.Printf("couldn't sync the append-only file: %v", err)
		}
	}
}

// incrementalFileIn reads manifest lines like: file appendonly.aof.1.incr.aof seq 1 type i
func incrementalFileIn(manifest, baseName string) (string, error) {
	data, err := os.ReadFile(manifest)
	if err != nil {
		return "", err
	}
	found := ""
	scanner := bufio.NewScanner(strings.NewReader(string(data)))
	for scanner.Scan() {
		words := splitWhitespace(scanner.Text())
		name, kind := "", ""
		for i := 0; i+1 < len(words); i += 2 {
			switch words[i] {
			case "file":
				name = words[i+1]
			case "type":
				kind = words[i+1]
			}
		}
		if kind == "i" && name != "" {
			found = name // if there are several, the last one is the newest
		}
	}
	if found == "" {
		found = baseName + ".1.incr.aof"
	}
	return found, nil
}

func replayFrom(path string, replay func([]string)) error {
	file, err := os.Open(path)
	if os.IsNotExist(err) {
		return nil
	}
	if err != nil {
		return err
	}
	defer file.Close()
	reader := newRespReader(file)
	for {
		command, err := reader.readCommand()
		if err != nil {
			// The end of the file, or a crash left half a command there.
			// Everything before it still counts.
			return nil
		}
		if len(command) > 0 {
			replay(command)
		}
	}
}
