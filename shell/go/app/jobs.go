package main

import (
	"fmt"
	"io"
	"sync"
)

type job struct {
	number   int
	pipeline *Pipeline
	command  string
}

// JobTable tracks background jobs. The mutex matters because `jobs` may run in a
// goroutine when it's part of a pipeline.
type JobTable struct {
	mu   sync.Mutex
	jobs []*job
}

// add numbers the job one above the newest one, so numbers free up as jobs finish.
func (t *JobTable) add(p *Pipeline, command string) int {
	t.mu.Lock()
	defer t.mu.Unlock()
	number := 1
	if len(t.jobs) > 0 {
		number = t.jobs[len(t.jobs)-1].number + 1
	}
	t.jobs = append(t.jobs, &job{number, p, command})
	return number
}

// report prints finished jobs, and running ones too for the jobs builtin, then
// forgets the finished ones.
func (t *JobTable) report(out io.Writer, includeRunning bool) {
	t.mu.Lock()
	defer t.mu.Unlock()
	var remaining []*job
	for i, j := range t.jobs {
		marker := ' '
		switch len(t.jobs) - 1 - i {
		case 0:
			marker = '+'
		case 1:
			marker = '-'
		}
		if j.pipeline.finished() {
			fmt.Fprintf(out, "[%d]%c  %-24s%s\n", j.number, marker, "Done", j.command)
			j.pipeline.stopStragglers()
		} else {
			if includeRunning {
				fmt.Fprintf(out, "[%d]%c  %-24s%s &\n", j.number, marker, "Running", j.command)
			}
			remaining = append(remaining, j)
		}
	}
	t.jobs = remaining
}
