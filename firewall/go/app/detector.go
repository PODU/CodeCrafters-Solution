package main

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"net/http"
	"strconv"
	"time"
)

const detectorDeadline = 200 * time.Millisecond

var detectorClient = &http.Client{
	Transport: &http.Transport{DisableKeepAlives: true, DisableCompression: true},
	CheckRedirect: func(*http.Request, []*http.Request) error {
		return http.ErrUseLastResponse
	},
}

// classify posts the inspection inputs to <detector>/classify. The whole
// exchange (connect, headers, body) shares one 200 ms deadline. Any failure
// returns ok=false so the caller can fail open.
func classify(detector string, inputs []string) (score int, ok bool) {
	if inputs == nil {
		inputs = []string{}
	}
	payload, err := json.Marshal(map[string][]string{"inputs": inputs})
	if err != nil {
		return 0, false
	}
	ctx, cancel := context.WithTimeout(context.Background(), detectorDeadline)
	defer cancel()
	request, err := http.NewRequestWithContext(ctx, http.MethodPost, detector+"/classify", bytes.NewReader(payload))
	if err != nil {
		return 0, false
	}
	request.Header.Set("Content-Type", "application/json")
	response, err := detectorClient.Do(request)
	if err != nil {
		return 0, false
	}
	defer response.Body.Close()
	body, err := io.ReadAll(response.Body)
	if err != nil || response.StatusCode != http.StatusOK {
		return 0, false
	}
	return parseScore(body)
}

// parseScore accepts exactly one JSON object whose "score" is an integer
// from 0 to 100.
func parseScore(body []byte) (int, bool) {
	decoder := json.NewDecoder(bytes.NewReader(body))
	decoder.UseNumber()
	var result map[string]any
	if err := decoder.Decode(&result); err != nil || result == nil {
		return 0, false
	}
	if _, err := decoder.Token(); err != io.EOF {
		return 0, false
	}
	n, ok := result["score"].(json.Number)
	if !ok {
		return 0, false
	}
	score, err := strconv.Atoi(n.String())
	if err != nil || score < 0 || score > 100 {
		return 0, false
	}
	return score, true
}
