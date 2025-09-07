package main

import (
	"bufio"
	"fmt"
	"os"
	"strings"
)

const defaultLogDir = "/tmp/kraft-combined-logs"

func main() {
	logDir := defaultLogDir
	if len(os.Args) > 1 {
		logDir = logDirFrom(os.Args[1])
	}
	b := &broker{addr: "0.0.0.0:9092", logDir: logDir}
	if err := b.run(); err != nil {
		fmt.Fprintln(os.Stderr, "Failed to run broker:", err)
		os.Exit(1)
	}
}

// logDirFrom takes log.dirs from server.properties, the same place a real broker looks.
// log.dirs can list several directories. We only ever use the first.
func logDirFrom(propertiesFile string) string {
	f, err := os.Open(propertiesFile)
	if err != nil {
		return defaultLogDir
	}
	defer f.Close()
	scanner := bufio.NewScanner(f)
	for scanner.Scan() {
		line := strings.TrimSpace(scanner.Text())
		if line == "" || line[0] == '#' || line[0] == '!' {
			continue
		}
		key, value, found := strings.Cut(line, "=")
		if !found {
			key, value, found = strings.Cut(line, ":")
		}
		if found && strings.TrimSpace(key) == "log.dirs" {
			if dir := strings.TrimSpace(strings.Split(value, ",")[0]); dir != "" {
				return dir
			}
		}
	}
	return defaultLogDir
}
