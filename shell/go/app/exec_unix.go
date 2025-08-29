//go:build !windows

package main

import "os"

func hasExecBit(info os.FileInfo) bool { return info.Mode()&0o111 != 0 }
