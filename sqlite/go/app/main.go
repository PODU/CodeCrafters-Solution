package main

import (
	"bufio"
	"errors"
	"fmt"
	"io"
	"os"
	"runtime"
	"slices"
	"strconv"
	"strings"
)

// ./your_program.sh <database path> <command>
func main() {
	if len(os.Args) < 3 {
		fmt.Fprintln(os.Stderr, "usage: ./your_program.sh <database path> <command>")
		os.Exit(1)
	}

	out := bufio.NewWriter(os.Stdout)
	err := run(os.Args[1], strings.TrimSpace(os.Args[2]), out)
	out.Flush()
	if err != nil {
		fmt.Fprintln(os.Stderr, "Error: "+err.Error())
		os.Exit(1)
	}
}

func run(path, command string, out io.Writer) (err error) {
	// Reading past the end of a damaged page is a bounds error. Report it, don't crash.
	defer func() {
		if r := recover(); r != nil {
			if _, ok := r.(runtime.Error); !ok {
				panic(r)
			}
			err = fmt.Errorf("%w (%v)", errMalformed, r)
		}
	}()
	d, err := openDatabase(path)
	if err != nil {
		return err
	}
	defer d.close()

	switch command {
	case ".dbinfo":
		return dbinfo(d, out)
	case ".tables":
		return tables(d, out)
	}
	if strings.HasPrefix(command, ".") {
		return errors.New("unknown command: " + command)
	}
	s, err := parseSelect(command)
	if err != nil {
		return err
	}
	return newQuery(d).run(s, out)
}

// Lines end in "\n" even on Windows, the way the sqlite3 shell prints them.

func dbinfo(d *database, out io.Writer) error {
	schema, err := d.schema()
	if err != nil {
		return err
	}
	tables := 0
	for _, entry := range schema {
		if entry.entryType == "table" {
			tables++
		}
	}
	_, err = io.WriteString(out, "database page size: "+strconv.Itoa(d.pageSize)+"\n"+
		"number of tables: "+strconv.Itoa(tables)+"\n")
	return err
}

// tables lists tables like the sqlite3 shell does: sorted, and without SQLite's own sqlite_ tables.
func tables(d *database, out io.Writer) error {
	schema, err := d.schema()
	if err != nil {
		return err
	}
	var names []string
	for _, entry := range schema {
		if entry.entryType == "table" && !strings.HasPrefix(entry.name, "sqlite_") {
			names = append(names, entry.name)
		}
	}
	slices.Sort(names)
	_, err = io.WriteString(out, strings.Join(names, " ")+"\n")
	return err
}
