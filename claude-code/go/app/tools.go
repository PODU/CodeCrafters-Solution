package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"
)

const (
	bashTimeoutSeconds = 120
	maxOutput          = 100_000
)

// Tools are the file and shell tools: their specifications for the model, and what they do when called.
type Tools struct {
	workingDirectory string
	languageServer   *LanguageServer // nil when there's no server to keep in sync
}

func newTools(workingDirectory string, languageServer *LanguageServer) *Tools {
	return &Tools{workingDirectory: workingDirectory, languageServer: languageServer}
}

const pathDescription = "Absolute path, or a path relative to the agent's current working directory."

func (t *Tools) specifications() []any {
	tools := []any{
		functionSpec("Read", "Read and return the contents of a file",
			object{{"file_path", stringProperty(pathDescription)}},
			"file_path"),
		functionSpec("Write", "Write content to a file",
			object{
				{"file_path", stringProperty(pathDescription)},
				{"content", stringProperty("The content to write to the file")},
			},
			"file_path", "content"),
		functionSpec("Bash", "Execute a shell command",
			object{{"command", stringProperty("The command to execute")}},
			"command"),
	}
	if t.languageServer != nil {
		tools = append(tools, functionSpec("LSP",
			"Returns raw language-server results with file URIs and zero-based UTF-16 ranges.",
			object{
				{"operation", object{{"type", "string"}, {"enum", []string{"goToDefinition", "findReferences"}}}},
				{"filePath", stringProperty(pathDescription)},
				{"line", object{{"type", "integer"}, {"minimum", 1},
					{"description", "1-based line number of the symbol."}}},
				{"character", object{{"type", "integer"}, {"minimum", 1},
					{"description", "1-based character offset in UTF-16 code units (same as character count for ASCII)."}}},
			},
			"operation", "filePath", "line", "character"))
	}
	return tools
}

// functionSpec is {"type": "function", "function": {name, description, parameters}}.
func functionSpec(name, description string, properties object, required ...string) object {
	return object{
		{"type", "function"},
		{"function", object{
			{"name", name},
			{"description", description},
			{"parameters", object{
				{"type", "object"},
				{"properties", properties},
				{"required", required},
			}},
		}},
	}
}

func stringProperty(description string) object {
	return object{{"type", "string"}, {"description", description}}
}

// run runs one of these tools. ok is false if the name isn't one of them.
func (t *Tools) run(name string, arguments map[string]json.RawMessage) (result string, ok bool, err error) {
	switch strings.ToLower(name) {
	case "read":
		file, err := t.path(arguments, "file_path")
		if err != nil {
			return "", true, err
		}
		result, err = t.read(file)
		return result, true, err
	case "write":
		file, err := t.path(arguments, "file_path")
		if err != nil {
			return "", true, err
		}
		content, err := text(arguments, "content")
		if err != nil {
			return "", true, err
		}
		result, err = t.write(file, content)
		return result, true, err
	case "bash":
		command, err := text(arguments, "command")
		if err != nil {
			return "", true, err
		}
		result, err = t.bash(command)
		return result, true, err
	case "lsp":
		if t.languageServer == nil {
			return "Error: no language server is configured", true, nil
		}
		operation, err := text(arguments, "operation")
		if err != nil {
			return "", true, err
		}
		file, err := t.path(arguments, "filePath")
		if err != nil {
			return "", true, err
		}
		result, err = t.languageServer.navigate(operation, file,
			asInt(arguments["line"], 0), asInt(arguments["character"], 0))
		return result, true, err
	}
	return "", false, nil
}

// read returns the contents exactly as they are, so the model can quote them.
func (t *Tools) read(file string) (string, error) {
	contents, err := readUTF8(file)
	if errors.Is(err, fs.ErrNotExist) {
		return "Error: file not found: " + file, nil
	}
	return contents, err
}

func (t *Tools) write(file, content string) (string, error) {
	if err := os.MkdirAll(filepath.Dir(file), 0o755); err != nil {
		return "", err
	}
	if err := os.WriteFile(file, []byte(content), 0o644); err != nil {
		return "", err
	}
	// The file is saved first, so the server is told about what's really on disk.
	if t.languageServer != nil {
		if err := t.languageServer.fileWritten(file, content); err != nil {
			return "", err
		}
	}
	return fmt.Sprintf("Wrote %d bytes to %s", len(content), file), nil
}

// bash runs the command with bash in the working directory. stdout and stderr come back together.
func (t *Tools) bash(command string) (string, error) {
	reader, writer, err := os.Pipe()
	if err != nil {
		return "", err
	}
	cmd := exec.Command("bash", "-c", command)
	cmd.Dir = t.workingDirectory
	cmd.Stdin = nil // the null device: commands can't wait on our stdin
	cmd.Stdout = writer
	cmd.Stderr = writer
	if err := cmd.Start(); err != nil {
		reader.Close()
		writer.Close()
		return "", err
	}
	writer.Close() // the child holds its own copy

	// Read on another goroutine, so a chatty command can't fill the pipe and stall.
	output := make(chan string, 1)
	go func() {
		data, _ := io.ReadAll(reader) // if the process goes away, whatever was read is kept
		reader.Close()
		output <- string(data)
	}()
	exited := make(chan struct{})
	go func() {
		cmd.Wait()
		close(exited)
	}()

	select {
	case <-exited:
	case <-time.After(bashTimeoutSeconds * time.Second):
		cmd.Process.Kill()
		text := ""
		select {
		case text = <-output:
		case <-time.After(time.Second):
		}
		return truncate(text) + "\nError: command timed out after " + strconv.Itoa(bashTimeoutSeconds) + " seconds", nil
	}
	result := truncate(<-output)
	exitCode := exitCodeOf(cmd.ProcessState)
	if exitCode == 0 {
		return result, nil
	}
	separator := "\n"
	if result == "" || strings.HasSuffix(result, "\n") {
		separator = ""
	}
	return result + separator + "Exit code: " + strconv.Itoa(exitCode), nil
}

// exitCodeOf reports a process killed by a signal as 128 + the signal, like the JVM does.
func exitCodeOf(state *os.ProcessState) int {
	if status, ok := state.Sys().(syscall.WaitStatus); ok && status.Signaled() {
		return 128 + int(status.Signal())
	}
	return state.ExitCode()
}

// truncate limits output to maxOutput UTF-16 code units, as the Java version counts characters.
func truncate(output string) string {
	output = string([]rune(output)) // malformed UTF-8 becomes U+FFFD, as Java decodes it
	length := utf16Length(output)
	if length <= maxOutput {
		return output
	}
	return utf16Prefix(output, maxOutput) +
		"\n... (output truncated, " + strconv.Itoa(length-maxOutput) + " more characters)"
}

// path resolves an argument against the working directory and normalizes it.
func (t *Tools) path(arguments map[string]json.RawMessage, name string) (string, error) {
	value, err := text(arguments, name)
	if err != nil {
		return "", err
	}
	if filepath.IsAbs(value) {
		return filepath.Clean(value), nil
	}
	return filepath.Join(t.workingDirectory, value), nil
}

// text is a required argument as text: a string's value, or any other value's JSON.
func text(arguments map[string]json.RawMessage, name string) (string, error) {
	value, ok := arguments[name]
	if !ok || kind(value) == 'n' || kind(value) == 0 {
		return "", errors.New("missing required argument: " + name)
	}
	if kind(value) == '"' {
		return asText(value), nil
	}
	return compactJSON(value), nil
}
