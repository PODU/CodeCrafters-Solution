package main

import (
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"syscall"
	"time"
)

// stragglerGrace is how long the rest of a pipeline gets once its last command is done.
const stragglerGrace = 200 * time.Millisecond

// In a pipeline each part is really a subshell, so these can't affect the shell.
var shellOnly = map[string]bool{"cd": true, "exit": true}

type process struct {
	cmd  *exec.Cmd
	done chan struct{}
}

func (p *process) exited() bool {
	select {
	case <-p.done:
		return true
	default:
		return false
	}
}

// Pipeline is everything started for one line. Its fate is decided by the last command.
type Pipeline struct {
	processes []*process
	last      <-chan struct{} // closes when the last command (program or builtin) is done
	lastPid   int
}

func (p *Pipeline) finished() bool {
	select {
	case <-p.last:
		return true
	default:
		return false
	}
}

func (p *Pipeline) wait() {
	<-p.last
	// `tail -f f | head -n 5` would hang if we waited for tail, which only notices that
	// head is gone on its next write. So the rest get a moment, then they're stopped.
	deadline := time.After(stragglerGrace)
	for _, proc := range p.processes {
		select {
		case <-proc.done:
		case <-deadline:
		}
	}
	p.stopStragglers()
}

func (p *Pipeline) stopStragglers() {
	for _, proc := range p.processes {
		if !proc.exited() {
			if proc.cmd.Process.Signal(syscall.SIGTERM) != nil {
				_ = proc.cmd.Process.Kill() // Windows can't deliver SIGTERM
			}
			<-proc.done
		}
	}
}

// pid is what `[1] 1234` shows: the last program, or the shell for an all-builtin job.
func (p *Pipeline) pid() int {
	if p.lastPid != 0 {
		return p.lastPid
	}
	if len(p.processes) > 0 {
		return p.processes[len(p.processes)-1].cmd.Process.Pid
	}
	return os.Getpid()
}

// outputs holds a command's redirection targets; empty means "wherever the pipeline sends it".
type outputs struct{ stdout, stderr string }

func (sh *Shell) startPipeline(commands []Command, background bool) *Pipeline {
	n := len(commands)
	readers := make([]*os.File, n) // what each command reads from, nil for the shell's stdin
	writers := make([]*os.File, n) // where each command writes to, nil for the shell's stdout
	for i := 0; i+1 < n; i++ {
		r, w, err := os.Pipe()
		if err != nil {
			fmt.Fprintf(os.Stderr, "shell: %v\n", err)
			return &Pipeline{last: closedChannel()}
		}
		writers[i], readers[i+1] = w, r
	}

	pipeline := &Pipeline{}
	inline := n == 1 && !background
	var last <-chan struct{}

	for i, command := range commands {
		targets, ok := sh.openRedirections(command)
		program := ""
		if ok && len(command.Argv) > 0 && !builtinNames[command.Argv[0]] {
			program, _ = sh.locate(command.Argv[0])
		}

		if program != "" {
			stdin := readers[i]
			if stdin == nil {
				stdin = os.Stdin
				if background {
					stdin = nil // exec.Cmd hands a nil Stdin the null device
				}
			}
			proc := sh.spawn(command, program, targets, stdin, writers[i])
			closeFile(readers[i])
			closeFile(writers[i])
			if proc != nil {
				pipeline.processes = append(pipeline.processes, proc)
				if i == n-1 {
					last = proc.done
					pipeline.lastPid = proc.cmd.Process.Pid
				}
			} else if i == n-1 {
				last = closedChannel()
			}
			continue
		}

		// Builtins never read stdin. Closing the reading end makes the writer get
		// SIGPIPE, which is how `ls | type exit` stays quiet.
		closeFile(readers[i])
		if !ok {
			closeFile(writers[i])
			if i == n-1 {
				last = closedChannel()
			}
			continue
		}
		if inline {
			sh.runInternally(command, targets, nil, false)
			last = closedChannel()
			continue
		}
		done := make(chan struct{})
		go func(command Command, sink *os.File) {
			defer close(done)
			sh.runInternally(command, targets, sink, true)
		}(command, writers[i])
		if i == n-1 {
			last = done
		}
	}

	pipeline.last = last
	return pipeline
}

func (sh *Shell) spawn(command Command, program string, targets outputs, stdin, stdout *os.File) *process {
	// argv[0] stays as typed, so the program sees its own short name.
	cmd := &exec.Cmd{Path: program, Args: command.Argv, Dir: sh.cwd, Stdin: stdin, Stdout: os.Stdout, Stderr: os.Stderr}
	if stdout != nil {
		cmd.Stdout = stdout
	}
	var files []*os.File
	defer func() {
		for _, f := range files {
			f.Close()
		}
	}()
	for fd, target := range map[int]string{1: targets.stdout, 2: targets.stderr} {
		if target == "" {
			continue
		}
		f, err := os.OpenFile(target, os.O_WRONLY|os.O_APPEND, 0)
		if err != nil {
			fmt.Fprintf(os.Stderr, "%s: %v\n", command.Argv[0], err)
			return nil
		}
		files = append(files, f)
		if fd == 1 {
			cmd.Stdout = f
		} else {
			cmd.Stderr = f
		}
	}
	if err := cmd.Start(); err != nil {
		fmt.Fprintf(os.Stderr, "%s: %v\n", command.Argv[0], err)
		return nil
	}
	proc := &process{cmd: cmd, done: make(chan struct{})}
	go func() {
		_ = cmd.Wait()
		close(proc.done)
	}()
	return proc
}

// openRedirections creates or truncates every target up front, like a shell does
// before running anything. After that every writer appends, so `cmd > f 2> f` doesn't
// have two streams overwriting each other.
func (sh *Shell) openRedirections(command Command) (outputs, bool) {
	var targets outputs
	for _, r := range command.Redirections {
		path := sh.resolve(r.Target)
		flags := os.O_WRONLY | os.O_CREATE | os.O_TRUNC
		if r.Append {
			flags = os.O_WRONLY | os.O_CREATE | os.O_APPEND
		}
		f, err := os.OpenFile(path, flags, 0o644)
		if err != nil {
			fmt.Fprintf(os.Stderr, "%s: %s\n", r.Target, describeOpenFailure(path))
			return outputs{}, false
		}
		f.Close()
		if r.Fd == 2 {
			targets.stderr = path
		} else {
			targets.stdout = path
		}
	}
	return targets, true
}

func describeOpenFailure(path string) string {
	if info, err := os.Stat(path); err == nil && info.IsDir() {
		return "Is a directory"
	}
	if info, err := os.Stat(filepath.Dir(path)); err == nil && info.IsDir() {
		return "Permission denied"
	}
	return "No such file or directory"
}

// runInternally runs a builtin, or reports an unknown command, which obeys 2> just the same.
func (sh *Shell) runInternally(command Command, targets outputs, sink *os.File, inSubshell bool) {
	if len(command.Argv) == 0 {
		closeFile(sink) // just a redirection, which has already been made
		return
	}
	var out io.Writer = os.Stdout
	var errOut io.Writer = os.Stderr
	if sink != nil {
		defer sink.Close()
		out = sink
	}
	for fd, target := range map[int]string{1: targets.stdout, 2: targets.stderr} {
		if target == "" {
			continue
		}
		f, err := os.OpenFile(target, os.O_WRONLY|os.O_APPEND, 0)
		if err != nil {
			fmt.Fprintf(os.Stderr, "%s: %v\n", command.Argv[0], err)
			return
		}
		defer f.Close()
		if fd == 1 {
			out = f
		} else {
			errOut = f
		}
	}

	name := command.Argv[0]
	if !builtinNames[name] {
		fmt.Fprintf(errOut, "%s: command not found\n", name)
	} else if !(inSubshell && shellOnly[name]) {
		sh.runBuiltin(command.Argv, out, errOut)
	}
}

func closeFile(f *os.File) {
	if f != nil {
		f.Close()
	}
}

func closedChannel() <-chan struct{} {
	ch := make(chan struct{})
	close(ch)
	return ch
}
