package main

// Logic tests driven by the shared fixtures in ../tests/fixtures/cases.json
// (override with FIREWALL_FIXTURES). Skipped when the file is absent, so the
// port stays a standalone repository.
//
//	go test ./app

import (
	"encoding/hex"
	"encoding/json"
	"errors"
	"net/http"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"testing"
)

type fixtures struct {
	Inspection []struct {
		Name    string          `json:"name"`
		Policy  json.RawMessage `json:"policy"`
		Method  string          `json:"method"`
		Target  string          `json:"target"`
		Headers [][2]string     `json:"headers"`
		Body    string          `json:"body"`
		BodyHex string          `json:"body_hex"`
		Inputs  []string        `json:"inputs"`
		Error   string          `json:"error"`
	} `json:"inspection"`
	Decisions []struct {
		Name    string   `json:"name"`
		Policy  string   `json:"policy"`
		Path    string   `json:"path"`
		Inputs  []string `json:"inputs"`
		MLScore *int     `json:"ml_score"`
		Rule    *string  `json:"rule"`
		Score   int      `json:"score"`
		Signals []string `json:"signals"`
	} `json:"decisions"`
	Policies       map[string]json.RawMessage `json:"policies"`
	DetectorScores []struct {
		Body  string `json:"body"`
		Score *int   `json:"score"`
	} `json:"detector_scores"`
	ResponseLeaks []struct {
		Body    string `json:"body"`
		BodyHex string `json:"body_hex"`
		Leak    bool   `json:"leak"`
	} `json:"response_leaks"`
	VirtualPatches []struct {
		Method string  `json:"method"`
		Path   string  `json:"path"`
		Body   string  `json:"body"`
		Rule   *string `json:"rule"`
	} `json:"virtual_patches"`
	PatchPolicy      []VirtualPatch `json:"patch_policy"`
	ResponsePatterns []string       `json:"response_patterns"`
}

func loadFixtures(t *testing.T) *fixtures {
	t.Helper()
	path := os.Getenv("FIREWALL_FIXTURES")
	if path == "" {
		path = filepath.Join("..", "..", "tests", "fixtures", "cases.json")
	}
	data, err := os.ReadFile(path)
	if err != nil {
		t.Skipf("shared fixtures not found (%s); set FIREWALL_FIXTURES", path)
	}
	var f fixtures
	if err := json.Unmarshal(data, &f); err != nil {
		t.Fatal(err)
	}
	return &f
}

func bodyBytes(text, hexText string) []byte {
	if hexText != "" {
		data, _ := hex.DecodeString(hexText)
		return data
	}
	return []byte(text)
}

func TestInspectionInputs(t *testing.T) {
	f := loadFixtures(t)
	for _, c := range f.Inspection {
		t.Run(c.Name, func(t *testing.T) {
			policy, err := parsePolicy(c.Policy)
			if err != nil {
				t.Fatal(err)
			}
			body := bodyBytes(c.Body, c.BodyHex)
			r := &http.Request{Method: "POST", Header: http.Header{}, ContentLength: int64(len(body))}
			for _, h := range c.Headers {
				r.Header.Add(h[0], h[1])
			}
			var inputs []string
			target, err := parseTarget(c.Target)
			if err == nil && policy.Inspection != nil && int64(len(body)) > policy.Inspection.MaxBodyBytes {
				err = errTooLarge
			}
			if err == nil {
				inputs, err = inspectionInputs(r, target, body, policy)
			}
			if c.Error != "" {
				var requestErr *RequestError
				if !errors.As(err, &requestErr) || requestErr.Rule != c.Error {
					t.Fatalf("expected %s, got inputs %q err %v", c.Error, inputs, err)
				}
				return
			}
			if err != nil {
				t.Fatalf("unexpected error %v", err)
			}
			if !slices.Equal(inputs, c.Inputs) {
				t.Fatalf("inputs: expected %q, got %q", c.Inputs, inputs)
			}
		})
	}
}

func TestDecisions(t *testing.T) {
	f := loadFixtures(t)
	for _, c := range f.Decisions {
		t.Run(c.Name, func(t *testing.T) {
			policy, err := parsePolicy(f.Policies[c.Policy])
			if err != nil {
				t.Fatal(err)
			}
			classifier := func([]string) (int, bool) {
				if c.MLScore == nil {
					return 0, false
				}
				return *c.MLScore, true
			}
			v := evaluate(policy, classifier, c.Path, c.Inputs)
			want := ""
			if c.Rule != nil {
				want = *c.Rule
			}
			if v.Rule != want || v.Score != c.Score {
				t.Fatalf("expected rule %q score %d, got %q %d", want, c.Score, v.Rule, v.Score)
			}
			got, expected := slices.Clone(v.Signals), slices.Clone(c.Signals)
			slices.Sort(got)
			slices.Sort(expected)
			if !reflect.DeepEqual(got, expected) && !(len(got) == 0 && len(expected) == 0) {
				t.Fatalf("signals: expected %v, got %v", expected, got)
			}
		})
	}
}

func TestDetectorScores(t *testing.T) {
	f := loadFixtures(t)
	for _, c := range f.DetectorScores {
		score, ok := parseScore([]byte(c.Body))
		if (c.Score == nil) == ok || (ok && score != *c.Score) {
			t.Errorf("%s: expected %v, got %d ok=%v", c.Body, c.Score, score, ok)
		}
	}
}

func TestResponseLeaks(t *testing.T) {
	f := loadFixtures(t)
	data, _ := json.Marshal(map[string]any{"response": map[string]any{"max_bytes": 65536, "deny_patterns": f.ResponsePatterns}})
	policy, err := parsePolicy(data)
	if err != nil {
		t.Fatal(err)
	}
	for _, c := range f.ResponseLeaks {
		body := bodyBytes(c.Body, c.BodyHex)
		if got := leaks(policy.Response, body); got != c.Leak {
			t.Errorf("%q: expected leak=%v, got %v", body, c.Leak, got)
		}
	}
}

func TestVirtualPatches(t *testing.T) {
	f := loadFixtures(t)
	for _, c := range f.VirtualPatches {
		got := firstFailingPatch(f.PatchPolicy, c.Method, c.Path, []byte(c.Body))
		want := ""
		if c.Rule != nil {
			want = *c.Rule
		}
		if got != want {
			t.Errorf("%s %s %s: expected %q, got %q", c.Method, c.Path, c.Body, want, got)
		}
	}
}

func TestCleanHeaders(t *testing.T) {
	in := http.Header{}
	in.Add("Connection", "X-Origin-Hop, x-comma-hop")
	in.Add("Connection", "X-Second-Hop")
	for _, name := range []string{"X-Origin-Hop", "X-Comma-Hop", "X-Second-Hop", "Keep-Alive", "Te", "X-Waf-Match", "x-WaF-Injected"} {
		in.Add(name, "v")
	}
	in.Add("Set-Cookie", "a=1")
	in.Add("Set-Cookie", "b=2")
	out := cleanHeaders(in)
	if len(out) != 1 || len(out.Values("Set-Cookie")) != 2 {
		t.Fatalf("unexpected headers after cleanup: %v", out)
	}
}
