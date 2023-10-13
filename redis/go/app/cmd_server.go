package main

import "strings"

// Commands about the server itself rather than any data.
func (s *server) serverCommands() map[string]handler {
	return map[string]handler{
		"PING":   s.ping,
		"ECHO":   func(c *client, args []string) []byte { return bulk(arg(args, 1)) },
		"CONFIG": s.configCommand,
		"INFO":   func(c *client, args []string) []byte { return bulk(s.replication.info()) },
		// redis-cli asks for command docs when it connects. An empty answer keeps it happy.
		"COMMAND": func(c *client, args []string) []byte { return replyEmptyArray },
	}
}

func (s *server) ping(c *client, args []string) []byte {
	if c.isSubscribed() {
		message := ""
		if len(args) > 1 {
			message = args[1]
		}
		return bulkArray([]string{"pong", message})
	}
	if len(args) > 1 {
		return bulk(args[1])
	}
	return simple("PONG")
}

func (s *server) configCommand(c *client, args []string) []byte {
	sub := arg(args, 1)
	if !strings.EqualFold(sub, "GET") {
		panic(commandError("ERR CONFIG subcommand '" + sub + "' isn't supported"))
	}
	var pairs []string
	for _, name := range args[2:] {
		if value, ok := s.config.get(name); ok {
			pairs = append(pairs, name, value)
		}
	}
	return bulkArray(pairs)
}
