package main

import (
	"bytes"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"
)

// git clone over the "smart" HTTP protocol (https://git-scm.com/docs/http-protocol):
//  1. GET  <url>/info/refs?service=git-upload-pack   which branches and tags exist
//  2. POST <url>/git-upload-pack                      "I want these", and a packfile comes back
//
// Then unpack the objects, write the refs, and check out the files.

const userAgent = "git/2.0 (codecrafters-go)"

var httpClient = &http.Client{Timeout: 5 * time.Minute} // follows redirects by default

type advertisement struct {
	names         []string          // in the order the server sent them
	refs          map[string]string // name -> hash
	defaultBranch string
}

// DefaultDirectoryFor is like git: https://github.com/user/project.git clones into "project".
func DefaultDirectoryFor(url string) string {
	name := strings.TrimRight(url, "/")
	name = name[strings.LastIndex(name, "/")+1:]
	return strings.TrimSuffix(name, ".git")
}

func Clone(url, directory string) error {
	url = strings.TrimRight(url, "/")
	ad, err := discoverRefs(url)
	if err != nil {
		return err
	}
	head, ok := ad.refs["HEAD"]
	if !ok {
		return errors.New("the remote repository is empty")
	}

	if err := os.MkdirAll(directory, 0o755); err != nil {
		return err
	}
	repo := NewRepository(directory)
	if err := repo.Init(ad.defaultBranch); err != nil {
		return err
	}
	var wants []string
	seen := map[string]bool{}
	for _, name := range ad.names {
		if hash := ad.refs[name]; !seen[hash] {
			seen[hash] = true
			wants = append(wants, hash)
		}
	}
	pack, err := fetchPack(url, wants)
	if err != nil {
		return err
	}
	count, err := UnpackInto(pack, repo)
	if err != nil {
		return err
	}
	fmt.Fprintf(os.Stderr, "Unpacked %d objects\n", count)

	// Branches become remote-tracking refs, as in a normal clone. The default
	// branch also gets a local branch, since it's the one we check out.
	for _, name := range ad.names {
		var err error
		if branch, ok := strings.CutPrefix(name, "refs/heads/"); ok {
			err = repo.WriteRef("refs/remotes/origin/"+branch, ad.refs[name])
		} else if strings.HasPrefix(name, "refs/tags/") {
			err = repo.WriteRef(name, ad.refs[name])
		}
		if err != nil {
			return err
		}
	}
	if err := repo.WriteRef("refs/heads/"+ad.defaultBranch, head); err != nil {
		return err
	}
	config := "[core]\n\trepositoryformatversion = 0\n\tbare = false\n" +
		"[remote \"origin\"]\n\turl = " + url + "\n\tfetch = +refs/heads/*:refs/remotes/origin/*\n" +
		"[branch \"" + ad.defaultBranch + "\"]\n\tremote = origin\n" +
		"\tmerge = refs/heads/" + ad.defaultBranch + "\n"
	if err := os.WriteFile(filepath.Join(repo.GitDir, "config"), []byte(config), 0o644); err != nil {
		return err
	}

	tree, err := TreeOf(repo, head)
	if err != nil {
		return err
	}
	var checkedOut []IndexEntry
	if err := Checkout(repo, tree, directory, "", &checkedOut); err != nil {
		return err
	}
	return WriteIndex(repo, checkedOut)
}

func send(req *http.Request) ([]byte, error) {
	req.Header.Set("User-Agent", userAgent)
	resp, err := httpClient.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("HTTP %d from %s", resp.StatusCode, req.URL)
	}
	return io.ReadAll(resp.Body)
}

func discoverRefs(url string) (*advertisement, error) {
	req, err := http.NewRequest(http.MethodGet, url+"/info/refs?service=git-upload-pack", nil)
	if err != nil {
		return nil, err
	}
	body, err := send(req)
	if err != nil {
		return nil, fmt.Errorf("couldn't list refs: %w", err)
	}

	// The body is pkt-lines: "<sha> <ref>". The first ref line also carries the
	// server's capabilities after a NUL, including which branch HEAD points to.
	ad := &advertisement{refs: map[string]string{}, defaultBranch: "main"}
	lines := &PktLineReader{data: body}
	for lines.HasMore() {
		line, err := lines.Next()
		if err != nil {
			return nil, err
		}
		if line == nil {
			continue // flush packets separate the service banner from the refs
		}
		text := strings.TrimRight(string(line), " \t\r\n")
		if strings.HasPrefix(text, "#") {
			continue
		}
		if refPart, capabilities, found := strings.Cut(text, "\x00"); found {
			for _, capability := range strings.Split(capabilities, " ") {
				if branch, ok := strings.CutPrefix(capability, "symref=HEAD:refs/heads/"); ok {
					ad.defaultBranch = branch
				}
			}
			text = refPart
		}
		hash, name, found := strings.Cut(text, " ")
		if !found || strings.HasSuffix(name, "^{}") {
			continue
		}
		if _, dup := ad.refs[name]; !dup {
			ad.names = append(ad.names, name)
		}
		ad.refs[name] = hash
	}
	if _, ok := ad.refs["HEAD"]; !ok {
		if hash, ok := ad.refs["refs/heads/"+ad.defaultBranch]; ok {
			ad.names = append(ad.names, "HEAD")
			ad.refs["HEAD"] = hash
		}
	}
	return ad, nil
}

// fetchPack asks for the given commits and everything they reference. No
// side-band, so the pack follows the NAK as-is.
func fetchPack(url string, wants []string) ([]byte, error) {
	var request bytes.Buffer
	for i, want := range wants {
		capabilities := ""
		if i == 0 {
			capabilities = " ofs-delta" // lets the server use the smaller kind of delta. We can read both.
		}
		writePktLine(&request, "want "+want+capabilities+"\n")
	}
	writeFlush(&request)
	writePktLine(&request, "done\n")

	req, err := http.NewRequest(http.MethodPost, url+"/git-upload-pack", &request)
	if err != nil {
		return nil, err
	}
	req.Header.Set("Content-Type", "application/x-git-upload-pack-request")
	req.Header.Set("Accept", "application/x-git-upload-pack-result")
	body, err := send(req)
	if err != nil {
		return nil, fmt.Errorf("couldn't fetch objects: %w", err)
	}

	// The server says NAK (we have no objects in common), and the raw pack follows.
	lines := &PktLineReader{data: body}
	for lines.HasMore() {
		line, err := lines.Next()
		if err != nil {
			return nil, err
		}
		if bytes.HasPrefix(line, []byte("NAK")) {
			return lines.Rest(), nil
		}
	}
	return nil, errors.New("the server's answer has no packfile in it")
}
