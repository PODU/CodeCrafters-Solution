//go:build !linux

package main

// terminal is a no-op away from Linux: the editor still works, just without raw mode.
type terminal struct{}

func newTerminal() *terminal      { return &terminal{} }
func (t *terminal) enterRawMode() {}
func (t *terminal) leaveRawMode() {}
