package main

import (
	"encoding/json"
	"fmt"
	"os"
	"regexp"
)

// Policy mirrors the JSON file passed with --policy. Every section is
// optional; a nil pointer means "not configured" and keeps earlier behavior.
type Policy struct {
	Mode           string         `json:"mode"`
	Denylist       []DenyRule     `json:"denylist"`
	Normalization  bool           `json:"normalization"`
	InspectHeaders []string       `json:"inspect_headers"`
	Heuristics     *Heuristics    `json:"heuristics"`
	Classifier     *Classifier    `json:"classifier"`
	Decisions      *Decisions     `json:"decisions"`
	Inspection     *Inspection    `json:"inspection"`
	Response       *ResponseRules `json:"response"`
	VirtualPatches []VirtualPatch `json:"virtual_patches"`
}

type DenyRule struct {
	ID   string `json:"id"`
	Term string `json:"term"`
}

type Heuristics struct {
	Threshold int      `json:"threshold"`
	Signals   []Signal `json:"signals"`
}

type Signal struct {
	ID      string `json:"id"`
	Pattern string `json:"pattern"`
	Weight  int    `json:"weight"`
	re      *regexp.Regexp
}

type Classifier struct {
	Threshold int `json:"threshold"`
}

type Thresholds struct {
	MLHigh          int `json:"ml_high"`
	MLMedium        int `json:"ml_medium"`
	HeuristicHigh   int `json:"heuristic_high"`
	HeuristicMedium int `json:"heuristic_medium"`
}

type RouteThresholds struct {
	Path string `json:"path"`
	Thresholds
}

type Decisions struct {
	Default Thresholds        `json:"default"`
	Routes  []RouteThresholds `json:"routes"`
}

type Inspection struct {
	MaxBodyBytes int64 `json:"max_body_bytes"`
}

type ResponseRules struct {
	MaxBytes     int64    `json:"max_bytes"`
	DenyPatterns []string `json:"deny_patterns"`
	patterns     []*regexp.Regexp
}

type VirtualPatch struct {
	ID            string   `json:"id"`
	Method        string   `json:"method"`
	Path          string   `json:"path"`
	Argument      string   `json:"argument"`
	AllowedValues []string `json:"allowed_values"`
}

func loadPolicy(path string) (*Policy, error) {
	data := []byte("{}")
	if path != "" {
		var err error
		if data, err = os.ReadFile(path); err != nil {
			return nil, err
		}
	}
	return parsePolicy(data)
}

func parsePolicy(data []byte) (*Policy, error) {
	policy := &Policy{}
	if err := json.Unmarshal(data, policy); err != nil {
		return nil, fmt.Errorf("parsing policy: %w", err)
	}
	if policy.Mode == "" {
		policy.Mode = "block"
	}
	if policy.Heuristics != nil {
		for i := range policy.Heuristics.Signals {
			signal := &policy.Heuristics.Signals[i]
			re, err := regexp.Compile(signal.Pattern)
			if err != nil {
				return nil, fmt.Errorf("signal %s: %w", signal.ID, err)
			}
			signal.re = re
		}
	}
	if policy.Response != nil {
		for _, pattern := range policy.Response.DenyPatterns {
			re, err := regexp.Compile(pattern)
			if err != nil {
				return nil, fmt.Errorf("response pattern %q: %w", pattern, err)
			}
			policy.Response.patterns = append(policy.Response.patterns, re)
		}
	}
	return policy, nil
}

// thresholdsFor selects the first route whose path equals the once-decoded
// request path exactly, falling back to the default thresholds.
func (d *Decisions) thresholdsFor(path string) Thresholds {
	for _, route := range d.Routes {
		if route.Path == path {
			return route.Thresholds
		}
	}
	return d.Default
}
