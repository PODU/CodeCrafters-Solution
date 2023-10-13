package main

import (
	"os"
	"path/filepath"
	"strconv"
	"strings"
)

// config holds the startup settings. Anything passed as --name value lands
// here and can be read back with CONFIG GET.
type config struct {
	values map[string]string
}

func configFromArgs(args []string) *config {
	dir, err := os.Getwd()
	if err == nil {
		dir, _ = filepath.Abs(dir)
	}
	c := &config{values: map[string]string{
		"port":           "6379",
		"dir":            dir,
		"dbfilename":     "dump.rdb",
		"appendonly":     "no",
		"appenddirname":  "appendonlydir",
		"appendfilename": "appendonly.aof",
		"appendfsync":    "everysec",
	}}
	for i := 0; i+1 < len(args); i += 2 {
		if strings.HasPrefix(args[i], "--") {
			c.values[strings.ToLower(args[i][2:])] = args[i+1]
		}
	}
	return c
}

func (c *config) get(name string) (string, bool) {
	v, ok := c.values[strings.ToLower(name)]
	return v, ok
}

func (c *config) port() (int, error) {
	return strconv.Atoi(c.values["port"])
}

func (c *config) appendOnly() bool {
	return strings.EqualFold(c.values["appendonly"], "yes")
}

// replicaOf is "host port" when we're a replica.
func (c *config) replicaOf() (string, bool) {
	v, ok := c.values["replicaof"]
	return v, ok
}
