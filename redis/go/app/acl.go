package main

import (
	"crypto/sha256"
	"encoding/hex"
	"slices"
	"strings"
)

// acl holds the users, their passwords, and AUTH. Guarded by the database lock.
type acl struct {
	users map[string]*user
}

type user struct {
	noPassword     bool
	passwordHashes []string
}

func newACL() *acl {
	// Out of the box the default user needs no password, so everyone gets in.
	return &acl{users: map[string]*user{"default": {noPassword: true}}}
}

// passwordlessLogin reports whether a brand new connection starts out logged in.
func (a *acl) passwordlessLogin() bool {
	return a.users["default"].noPassword
}

func (s *server) aclCommands() map[string]handler {
	return map[string]handler{
		"ACL":  s.aclCommand,
		"AUTH": s.auth,
	}
}

func (s *server) aclCommand(c *client, args []string) []byte {
	sub := arg(args, 1)
	switch strings.ToUpper(sub) {
	case "WHOAMI":
		return bulk(c.username)
	case "GETUSER":
		return s.acl.describe(arg(args, 2))
	case "SETUSER":
		name := arg(args, 2)
		u, ok := s.acl.users[name]
		if !ok {
			u = &user{}
			s.acl.users[name] = u
		}
		for _, rule := range args[3:] {
			u.apply(rule)
		}
		return replyOK
	}
	panic(commandError("ERR unknown subcommand '" + sub + "'"))
}

func (a *acl) describe(name string) []byte {
	u, ok := a.users[name]
	if !ok {
		return replyNullBulk
	}
	flags := []string{}
	if u.noPassword {
		flags = append(flags, "nopass")
	}
	return array([][]byte{
		bulk("flags"), bulkArray(flags),
		bulk("passwords"), bulkArray(u.passwordHashes),
	})
}

func (u *user) apply(rule string) {
	switch {
	case strings.HasPrefix(rule, ">"):
		u.passwordHashes = append(u.passwordHashes, sha256Hex(rule[1:]))
		u.noPassword = false
	case strings.HasPrefix(rule, "<"):
		if i := slices.Index(u.passwordHashes, sha256Hex(rule[1:])); i >= 0 {
			u.passwordHashes = slices.Delete(u.passwordHashes, i, i+1)
		}
	case strings.EqualFold(rule, "nopass"):
		u.noPassword = true
		u.passwordHashes = nil
	case strings.EqualFold(rule, "resetpass"):
		u.noPassword = false
		u.passwordHashes = nil
	case strings.EqualFold(rule, "on"), strings.EqualFold(rule, "off"):
	default:
		panic(commandError("ERR Error in ACL SETUSER modifier '" + rule + "': Syntax error"))
	}
}

// auth handles AUTH password, or AUTH username password.
func (s *server) auth(c *client, args []string) []byte {
	if len(args) < 2 {
		panic(arityError{})
	}
	name := "default"
	if len(args) > 2 {
		name = args[1]
	}
	password := args[len(args)-1]

	u, ok := s.acl.users[name]
	if !ok || !(u.noPassword || slices.Contains(u.passwordHashes, sha256Hex(password))) {
		return errorReply("WRONGPASS invalid username-password pair or user is disabled.")
	}
	c.authenticated = true
	c.username = name
	return replyOK
}

// sha256Hex is what we keep instead of a password: like Redis, never the password itself.
func sha256Hex(text string) string {
	sum := sha256.Sum256([]byte(text))
	return hex.EncodeToString(sum[:])
}
