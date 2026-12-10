package main

import (
	"net/http"
	"strconv"
	"strings"
)

// Verdict is the request-side outcome plus the diagnostics reported to the
// client (never to the origin).
type Verdict struct {
	Rule           string // empty when the request is allowed
	Heuristics     bool   // heuristics configured: report score headers
	Score          int
	Signals        []string
	DetectorStatus string // "", "ok" or "unavailable"
	MLScore        int
}

func (v *Verdict) apply(header http.Header) {
	if v.Heuristics {
		header.Set("X-WAF-Score", strconv.Itoa(v.Score))
		if len(v.Signals) > 0 {
			header.Set("X-WAF-Signals", strings.Join(v.Signals, ","))
		}
	}
	if v.DetectorStatus != "" {
		header.Set("X-WAF-Detector-Status", v.DetectorStatus)
		if v.DetectorStatus == "ok" {
			header.Set("X-WAF-ML-Score", strconv.Itoa(v.MLScore))
		}
	}
}

func firstDenyMatch(rules []DenyRule, inputs []string) string {
	for _, rule := range rules {
		for _, input := range inputs {
			if strings.Contains(input, rule.Term) {
				return rule.ID
			}
		}
	}
	return ""
}

// heuristicScore sums the weights of distinct signals matching any input.
func heuristicScore(h *Heuristics, inputs []string) (int, []string) {
	score, fired := 0, []string{}
	for _, signal := range h.Signals {
		for _, input := range inputs {
			if signal.re.MatchString(input) {
				score += signal.Weight
				fired = append(fired, signal.ID)
				break
			}
		}
	}
	return score, fired
}

// ClassifyFunc scores inspection inputs; ok=false means the detector is unavailable.
type ClassifyFunc func(inputs []string) (score int, ok bool)

// evaluate runs denylist, heuristics, the ML detector and route decisions.
func evaluate(policy *Policy, classifier ClassifyFunc, path string, inputs []string) *Verdict {
	v := &Verdict{Rule: firstDenyMatch(policy.Denylist, inputs)}
	if policy.Heuristics != nil {
		v.Heuristics = true
		v.Score, v.Signals = heuristicScore(policy.Heuristics, inputs)
	}
	mlOK := false
	if policy.Classifier != nil {
		v.MLScore, mlOK = classifier(inputs)
		v.DetectorStatus = "unavailable"
		if mlOK {
			v.DetectorStatus = "ok"
		}
	}
	if v.Rule != "" {
		return v
	}
	if mlOK && policy.Decisions != nil {
		t := policy.Decisions.thresholdsFor(path)
		switch {
		case v.Heuristics && v.Score >= t.HeuristicHigh:
			v.Rule = "heuristic_high"
		case v.MLScore >= t.MLHigh:
			v.Rule = "ml_high"
		case v.MLScore >= t.MLMedium && v.Heuristics && v.Score >= t.HeuristicMedium:
			v.Rule = "combined_scores"
		}
		return v
	}
	if v.Heuristics && v.Score >= policy.Heuristics.Threshold {
		v.Rule = "heuristic_score"
	} else if mlOK && v.MLScore >= policy.Classifier.Threshold {
		v.Rule = "ml_score"
	}
	return v
}

// firstFailingPatch returns the ID of the first matching virtual patch the
// request body does not satisfy.
func firstFailingPatch(patches []VirtualPatch, method, path string, body []byte) string {
	for _, patch := range patches {
		if patch.Method != method || patch.Path != path {
			continue
		}
		if !patchAllows(patch, body) {
			return patch.ID
		}
	}
	return ""
}

func patchAllows(patch VirtualPatch, body []byte) bool {
	value, err := parseStrictJSON(body)
	if err != nil || value.kind != 'o' {
		return false
	}
	var argument *jsonValue
	for i, key := range value.keys {
		if key == patch.Argument {
			argument = value.members[i]
		}
	}
	if argument == nil || argument.kind != 'a' || len(argument.members) == 0 {
		return false
	}
	for _, item := range argument.members {
		if item.kind != 's' || !contains(patch.AllowedValues, item.str) {
			return false
		}
	}
	return true
}

func contains(list []string, value string) bool {
	for _, item := range list {
		if item == value {
			return true
		}
	}
	return false
}
