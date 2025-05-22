package main

import (
	"fmt"
	"os"
	"strings"
)

const usage = "Usage: ./your_program.sh [-E] [-o] [-r] [--color=WHEN] PATTERN [FILE...]"

func main() {
	var opts Options
	opts.Color = "never"
	pattern, havePattern := "", false
	var files []string
	optionsOver := false

	args := os.Args[1:]
	for i := 0; i < len(args); i++ {
		arg := args[i]
		switch {
		case optionsOver || !strings.HasPrefix(arg, "-") || arg == "-":
			if !havePattern {
				pattern, havePattern = arg, true
			} else {
				files = append(files, arg)
			}
		case arg == "--":
			optionsOver = true
		case strings.HasPrefix(arg, "--color"):
			when := "auto"
			if strings.HasPrefix(arg, "--color=") {
				when = strings.TrimPrefix(arg, "--color=")
			}
			if when != "always" && when != "never" && when != "auto" {
				fail(fmt.Sprintf("invalid argument '%s' for '--color'", when))
			}
			opts.Color = when
		case arg == "-e" && i+1 < len(args):
			i++
			pattern, havePattern = args[i], true
		default:
			// Short flags can be bunched together, as in -oE.
			for _, flag := range arg[1:] {
				switch flag {
				case 'E': // extended syntax is the only kind we speak
				case 'o':
					opts.OnlyMatching = true
				case 'r':
					opts.Recursive = true
				default:
					fail(fmt.Sprintf("invalid option -- '%c'", flag))
				}
			}
		}
	}
	if !havePattern {
		fail("")
	}

	re, err := Compile(pattern)
	if err != nil {
		fmt.Fprintf(os.Stderr, "grep: %v\n", err)
		os.Exit(2)
	}

	// The matcher recurses once or twice per character; goroutine stacks grow, so long lines are fine.
	os.Exit(NewGrep(re, opts).Run(files))
}

func fail(message string) {
	if message != "" {
		fmt.Fprintln(os.Stderr, "grep: "+message)
	}
	fmt.Fprintln(os.Stderr, usage)
	os.Exit(2)
}
