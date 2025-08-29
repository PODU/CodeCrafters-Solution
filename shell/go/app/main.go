package main

import (
	"fmt"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
)

const prompt = "$ "

// Shell is the read-eval-print loop plus the state that builtins are allowed to change.
type Shell struct {
	cwd               string
	variables         map[string]*string // nil value: declared without a value
	completionScripts map[string]string
	history           *History
	jobs              *JobTable
	editor            *LineEditor
}

func main() {
	// Ctrl-C goes to the whole foreground process group. It should stop the running
	// command and leave the shell alone. Unlike ignoring it, catching it resets on exec.
	interrupts := make(chan os.Signal, 1)
	signal.Notify(interrupts, os.Interrupt)
	go func() {
		for range interrupts {
		}
	}()

	cwd, err := os.Getwd()
	if err != nil {
		cwd = "."
	}
	sh := &Shell{
		cwd:               cwd,
		variables:         map[string]*string{},
		completionScripts: map[string]string{},
		history:           &History{},
		jobs:              &JobTable{},
	}
	sh.editor = newLineEditor(sh)
	os.Exit(sh.run())
}

func (sh *Shell) run() (status int) {
	historyFile, hasHistoryFile := os.LookupEnv("HISTFILE")
	if hasHistoryFile {
		sh.history.loadAtStartup(sh.resolve(historyFile))
	}
	defer func() {
		if r := recover(); r != nil {
			exit, ok := r.(exitRequest)
			if !ok {
				panic(r)
			}
			status = exit.status
		}
		if hasHistoryFile {
			_ = sh.history.appendUnsavedTo(sh.resolve(historyFile))
		}
	}()

	for {
		sh.jobs.report(os.Stdout, false)
		line, ok := sh.editor.readLine(prompt)
		if !ok {
			return 0
		}
		if strings.TrimSpace(line) == "" {
			continue
		}
		sh.history.add(line)
		sh.execute(line)
	}
}

func (sh *Shell) execute(line string) {
	parsed, err := parseLine(line, sh.variable)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		return
	}
	if len(parsed.Commands) == 0 {
		return
	}
	pipeline := sh.startPipeline(parsed.Commands, parsed.Background)
	if parsed.Background {
		command := strings.TrimSpace(strings.TrimSuffix(strings.TrimSpace(line), "&"))
		number := sh.jobs.add(pipeline, command)
		fmt.Printf("[%d] %d\n", number, pipeline.pid())
	} else {
		pipeline.wait()
	}
}

// variable looks in the shell variables first, then the environment.
func (sh *Shell) variable(name string) (string, bool) {
	if value, ok := sh.variables[name]; ok && value != nil {
		return *value, true
	}
	return os.LookupEnv(name)
}

func (sh *Shell) resolve(path string) string {
	if filepath.IsAbs(path) {
		return path
	}
	return filepath.Join(sh.cwd, path)
}
