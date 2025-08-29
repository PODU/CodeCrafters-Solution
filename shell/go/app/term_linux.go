//go:build linux

package main

import (
	"syscall"
	"unsafe"
)

// terminal flips the tty between raw and its original settings. It does nothing when
// stdin isn't a terminal.
type terminal struct {
	original *syscall.Termios
}

func ioctlTermios(request uintptr, t *syscall.Termios) error {
	_, _, errno := syscall.Syscall(syscall.SYS_IOCTL, 0, request, uintptr(unsafe.Pointer(t)))
	if errno != 0 {
		return errno
	}
	return nil
}

func newTerminal() *terminal {
	var t syscall.Termios
	if ioctlTermios(syscall.TCGETS, &t) != nil {
		return &terminal{} // not a terminal
	}
	return &terminal{original: &t}
}

func (t *terminal) enterRawMode() {
	if t.original == nil {
		return
	}
	raw := *t.original
	// Without ISIG, Ctrl-C reaches us as a plain byte and can clear the line. Output
	// processing stays on, so "\n" still moves to the start of the next line.
	raw.Lflag &^= syscall.ICANON | syscall.ECHO | syscall.ISIG
	raw.Cc[syscall.VMIN] = 1
	raw.Cc[syscall.VTIME] = 0
	_ = ioctlTermios(syscall.TCSETS, &raw)
}

func (t *terminal) leaveRawMode() {
	if t.original != nil {
		_ = ioctlTermios(syscall.TCSETS, t.original)
	}
}
