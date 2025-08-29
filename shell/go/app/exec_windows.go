//go:build windows

package main

import "os"

// Windows has no execute bits, so any regular file counts.
func hasExecBit(os.FileInfo) bool { return true }
