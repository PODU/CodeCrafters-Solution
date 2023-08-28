package main

import (
	"fmt"
	"os"
	"strconv"
)

const defaultPort = 4221

// ./your_program.sh [--directory <dir>]
func main() {
	args := os.Args[1:]
	directory, haveDirectory := "", false
	for i := 0; i < len(args); i++ {
		if args[i] == "--directory" && i+1 < len(args) {
			i++
			directory, haveDirectory = args[i], true
		} else {
			fmt.Fprintln(os.Stderr, "usage: ./your_program.sh [--directory <dir>]")
			os.Exit(1)
		}
	}

	// PORT lets several copies run side by side for local testing. CodeCrafters never sets it.
	port := defaultPort
	if value := os.Getenv("PORT"); value != "" {
		parsed, err := strconv.Atoi(value)
		if err != nil {
			fmt.Fprintln(os.Stderr, "bad PORT: "+value)
			os.Exit(1)
		}
		port = parsed
	}

	routes, err := newRoutes(directory, haveDirectory)
	if err == nil {
		err = newServer(routes).serve(port)
	}
	fmt.Fprintln(os.Stderr, "Server stopped: "+err.Error())
	os.Exit(1)
}
