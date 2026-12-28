package main

import (
	"fmt"
	"os"
	"strconv"
	"strings"
)

const defaultPort = 2053

// ./your_program.sh [--resolver <ip>:<port>]
func main() {
	args := os.Args[1:]
	var resolver *forwarder
	for i := 0; i < len(args); i++ {
		if args[i] == "--resolver" && i+1 < len(args) {
			i++
			resolver = parseResolver(args[i])
		} else {
			fmt.Fprintln(os.Stderr, "usage: ./your_program.sh [--resolver <ip>:<port>]")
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

	err := newServer(resolver).serve(port)
	fmt.Fprintln(os.Stderr, "Server stopped: "+err.Error())
	os.Exit(1)
}

// parseResolver reads "1.2.3.4:53". The port is split off at the last colon, and defaults to 53.
func parseResolver(address string) *forwarder {
	colon := strings.LastIndex(address, ":")
	if colon < 0 {
		return newForwarder(address, 53)
	}
	port, err := strconv.Atoi(address[colon+1:])
	if err != nil || port < 0 || port > 0xFFFF {
		fmt.Fprintln(os.Stderr, "bad resolver port: "+address[colon+1:])
		os.Exit(1)
	}
	return newForwarder(address[:colon], port)
}
