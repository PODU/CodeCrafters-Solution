package main

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
)

// LanguageServer is code navigation through the course's language server,
// using the supplied LSPClient for transport. It owns the document messages:
// which files the server has open, and at which version.
type LanguageServer struct {
	client *LSPClient
	// extensionToLanguage maps ".py" to "python", from the server's configuration.
	extensionToLanguage map[string]string
	// openDocuments is the version last sent for each open document, keyed by URI.
	openDocuments map[string]int
}

// connectLanguageServer connects when the course transport is
// available (CODECRAFTERS_LSP_URL is set), and otherwise returns nil.
func connectLanguageServer() (*LanguageServer, error) {
	if _, ok := os.LookupEnv("CODECRAFTERS_LSP_URL"); !ok {
		return nil, nil
	}
	client, err := NewLSPClient()
	if err != nil {
		return nil, err
	}
	reply, err := client.Call("configuration", "{}")
	if err != nil {
		return nil, err
	}
	configuration, err := readTree(reply)
	if err != nil {
		return nil, err
	}
	server := &LanguageServer{
		client:              client,
		extensionToLanguage: map[string]string{},
		openDocuments:       map[string]int{},
	}
	for extension, language := range members(field(configuration, "extensionToLanguage")) {
		server.extensionToLanguage[extension] = asText(language)
	}
	return server, nil
}

// navigate runs a definition or references lookup. line and character are
// one-based, as the tool advertises them; the protocol counts from zero. The
// server's answer is returned as it came, so the model sees the real URIs and
// ranges.
func (s *LanguageServer) navigate(operation, file string, line, character int) (string, error) {
	var method string
	switch operation {
	case "goToDefinition":
		method = "textDocument/definition"
	case "findReferences":
		method = "textDocument/references"
	default:
		return "", errors.New("unknown LSP operation: " + operation)
	}
	if line < 1 || character < 1 {
		return "", errors.New("line and character are one-based, so both must be at least 1")
	}
	uri, err := s.ensureOpen(file)
	if err != nil {
		return "", err
	}

	params := object{
		{"textDocument", object{{"uri", uri}}},
		{"position", object{{"line", line - 1}, {"character", character - 1}}},
	}
	if method == "textDocument/references" {
		// Include the definition itself, so the model sees every place that names the symbol.
		params = append(params, member{"context", object{{"includeDeclaration", true}}})
	}
	request, err := message(method, params)
	if err != nil {
		return "", err
	}
	return s.client.Call("request", request)
}

// fileWritten tells the server a file changed on disk after a Write, so later
// lookups see the new code. Open documents get didChange with the next version;
// others are opened now with their new contents. Files the server doesn't
// handle are skipped.
func (s *LanguageServer) fileWritten(file, contents string) error {
	language, ok := s.languageOf(file)
	if !ok {
		return nil
	}
	uri := fileURI(file)
	version, open := s.openDocuments[uri]
	if !open {
		return s.open(uri, language, contents)
	}
	params := object{
		{"textDocument", object{{"uri", uri}, {"version", version + 1}}},
		// Full synchronization: the whole new text, with no range.
		{"contentChanges", []object{{{"text", contents}}}},
	}
	notification, err := message("textDocument/didChange", params)
	if err != nil {
		return err
	}
	if _, err := s.client.Call("notify", notification); err != nil {
		return err
	}
	s.openDocuments[uri] = version + 1
	return nil
}

// ensureOpen sends didOpen with the file's current contents unless the server
// already has it. It returns the file's URI.
func (s *LanguageServer) ensureOpen(file string) (string, error) {
	uri := fileURI(file)
	if _, open := s.openDocuments[uri]; !open {
		language, ok := s.languageOf(file)
		if !ok {
			return "", fmt.Errorf("the language server doesn't handle %s", filepath.Base(file))
		}
		contents, err := readUTF8(file)
		if err != nil {
			return "", err
		}
		if err := s.open(uri, language, contents); err != nil {
			return "", err
		}
	}
	return uri, nil
}

func (s *LanguageServer) open(uri, language, text string) error {
	notification, err := message("textDocument/didOpen", object{
		{"textDocument", object{
			{"uri", uri},
			{"languageId", language},
			{"version", 1},
			{"text", text},
		}},
	})
	if err != nil {
		return err
	}
	if _, err := s.client.Call("notify", notification); err != nil {
		return err
	}
	s.openDocuments[uri] = 1 // only once the server has really received it
	return nil
}

func (s *LanguageServer) languageOf(file string) (string, bool) {
	name := filepath.Base(file)
	dot := strings.LastIndex(name, ".")
	if dot < 0 {
		return "", false
	}
	language, ok := s.extensionToLanguage[name[dot:]]
	return language, ok
}

func message(method string, params object) (string, error) {
	text, err := encodeJSON(object{{"method", method}, {"params", params}})
	return string(text), err
}

// fileURI is a file's URI as Java's Path.toUri() writes it: file:///path, with
// every byte outside the URI path characters percent-encoded, and a trailing
// slash for a directory.
func fileURI(path string) string {
	slashed := filepath.ToSlash(path)
	if !strings.HasPrefix(slashed, "/") {
		slashed = "/" + slashed // a Windows drive path, C:/...
	}
	if info, err := os.Stat(path); err == nil && info.IsDir() && !strings.HasSuffix(slashed, "/") {
		slashed += "/"
	}
	var uri strings.Builder
	uri.WriteString("file://")
	for i := 0; i < len(slashed); i++ {
		c := slashed[i]
		if isURIPathByte(c) {
			uri.WriteByte(c)
		} else {
			fmt.Fprintf(&uri, "%%%02X", c)
		}
	}
	return uri.String()
}

func isURIPathByte(c byte) bool {
	switch {
	case c >= 'a' && c <= 'z', c >= 'A' && c <= 'Z', c >= '0' && c <= '9':
		return true
	}
	return strings.IndexByte("-_.!~*'()"+":@&=+$,"+";/", c) >= 0
}
