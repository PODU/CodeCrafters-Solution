package main

import (
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"strconv"
	"strings"
)

// routes holds the endpoints:
//
//	GET  /                  200, empty
//	GET  /echo/{text}       the text back, as text/plain
//	GET  /user-agent        the User-Agent header back
//	GET  /files/{name}      a file from the --directory
//	POST /files/{name}      saves the body as a file in the --directory
//
// HEAD works wherever GET does.
type routes struct {
	directory     string // absolute and cleaned
	haveDirectory bool   // false when --directory wasn't given
}

func newRoutes(directory string, haveDirectory bool) (*routes, error) {
	if !haveDirectory {
		return &routes{}, nil
	}
	absolute, err := filepath.Abs(directory)
	if err != nil {
		return nil, err
	}
	return &routes{absolute, true}, nil
}

func (rt *routes) handle(req *request) (*response, error) {
	path := req.path()
	method := req.method
	if method == "HEAD" {
		method = "GET"
	}

	switch {
	case path == "/":
		if method != "GET" {
			return notAllowed("GET, HEAD"), nil
		}
		return newResponse(200), nil
	case strings.HasPrefix(path, "/echo/"):
		if method != "GET" {
			return notAllowed("GET, HEAD"), nil
		}
		return textResponse(strings.TrimPrefix(path, "/echo/")), nil
	case path == "/user-agent":
		if method != "GET" {
			return notAllowed("GET, HEAD"), nil
		}
		userAgent, _ := req.header("User-Agent")
		return textResponse(userAgent), nil
	case strings.HasPrefix(path, "/files/") && rt.haveDirectory:
		name := strings.TrimPrefix(path, "/files/")
		switch method {
		case "GET":
			return rt.readFile(name)
		case "POST":
			return rt.writeFile(name, req.body)
		default:
			return notAllowed("GET, HEAD, POST"), nil
		}
	}
	return newResponse(404), nil
}

func (rt *routes) readFile(name string) (*response, error) {
	file, ok := rt.resolve(name)
	if !ok {
		return newResponse(404), nil
	}
	if info, err := os.Stat(file); err != nil || !info.Mode().IsRegular() {
		return newResponse(404), nil
	}
	content, err := os.ReadFile(file)
	if errors.Is(err, fs.ErrNotExist) {
		return newResponse(404), nil // deleted just now
	}
	if err != nil {
		return nil, err
	}
	return newResponse(200).setBody("application/octet-stream", content), nil
}

func (rt *routes) writeFile(name string, content []byte) (*response, error) {
	file, ok := rt.resolve(name)
	if !ok {
		return newResponse(403), nil
	}
	if info, err := os.Stat(file); err == nil && info.IsDir() {
		return newResponse(403), nil
	}
	if err := os.MkdirAll(filepath.Dir(file), 0o755); err != nil {
		return nil, err
	}
	if err := os.WriteFile(file, content, 0o644); err != nil {
		return nil, err
	}
	return newResponse(201), nil
}

// resolve maps a name from the URL to a file in the directory. ok is false for
// names that would escape it, like "../../etc/passwd".
func (rt *routes) resolve(name string) (file string, ok bool) {
	decoded, ok := percentDecode(name)
	if !ok || decoded == "" || strings.ContainsRune(decoded, 0) {
		return "", false
	}
	// An absolute name replaces the directory instead of joining it, and is then rejected below.
	if filepath.IsAbs(decoded) {
		file = filepath.Clean(decoded)
	} else {
		file = filepath.Join(rt.directory, decoded)
	}
	relative, err := filepath.Rel(rt.directory, file)
	if err != nil || relative == "." || relative == ".." || strings.HasPrefix(relative, ".."+string(filepath.Separator)) {
		return "", false
	}
	return file, true
}

// percentDecode turns %2F and friends back into characters. ok is false if an escape is broken.
// Names without escapes go through the UTF-8 decode too, or a raw "é" would become "Ã©".
func percentDecode(text string) (string, bool) {
	// Each character of the request line stands for one byte (see latin1).
	chars := []rune(text)
	out := make([]byte, 0, len(chars))
	for i := 0; i < len(chars); i++ {
		if chars[i] != '%' {
			out = append(out, byte(chars[i]))
			continue
		}
		if i+2 >= len(chars) {
			return "", false
		}
		high, low := hexDigit(chars[i+1]), hexDigit(chars[i+2])
		if high < 0 || low < 0 {
			return "", false
		}
		out = append(out, byte(high<<4|low))
		i += 2
	}
	return strings.ToValidUTF8(string(out), "�"), true
}

func hexDigit(c rune) int {
	switch {
	case '0' <= c && c <= '9':
		return int(c - '0')
	case 'a' <= c && c <= 'f':
		return int(c-'a') + 10
	case 'A' <= c && c <= 'F':
		return int(c-'A') + 10
	}
	return -1
}

func notAllowed(allowed string) *response {
	return newResponse(405).setHeader("Allow", allowed)
}

// acceptsGzip picks gzip if the client's Accept-Encoding lists it, like "deflate, gzip;q=0.8".
// A q of 0 means "not this one".
func acceptsGzip(req *request) bool {
	accepted, ok := req.header("Accept-Encoding")
	if !ok {
		return false
	}
	for _, entry := range strings.Split(accepted, ",") {
		parts := strings.Split(entry, ";")
		if strings.ToLower(strings.TrimSpace(parts[0])) != "gzip" {
			continue
		}
		for _, parameter := range parts[1:] {
			parameter = strings.ToLower(strings.TrimSpace(parameter))
			if q, found := strings.CutPrefix(parameter, "q="); found {
				value, err := strconv.ParseFloat(q, 64)
				return err == nil && value > 0
			}
		}
		return true
	}
	return false
}
