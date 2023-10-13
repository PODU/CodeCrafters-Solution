package main

import (
	"fmt"
	"os"
)

func main() {
	config := configFromArgs(os.Args[1:])
	srv := newServer(config)
	if err := srv.restorePersistedData(); err != nil {
		fmt.Fprintln(os.Stderr, "Couldn't load persisted data:", err)
		os.Exit(1)
	}
	if err := srv.run(); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}
