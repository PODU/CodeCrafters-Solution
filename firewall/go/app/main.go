package main

import (
	"bytes"
	"errors"
	"flag"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"strconv"
	"strings"
	"time"
)

// Firewall is an inbound HTTP firewall (reverse proxy + WAF) in front of a
// single origin.
type Firewall struct {
	origin     string // base URL, no trailing slash
	originHost string
	detector   string
	policy     *Policy
	client     *http.Client
}

func main() {
	origin := flag.String("origin", "", "protected application base URL")
	detector := flag.String("detector", "", "ML detector base URL")
	policyPath := flag.String("policy", "", "path to the JSON policy file")
	flag.Parse()

	policy, err := loadPolicy(*policyPath)
	if err != nil {
		fmt.Fprintln(os.Stderr, "policy:", err)
		os.Exit(1)
	}
	originURL, err := url.Parse(strings.TrimRight(*origin, "/"))
	if err != nil {
		fmt.Fprintln(os.Stderr, "origin:", err)
		os.Exit(1)
	}
	firewall := &Firewall{
		origin:     strings.TrimRight(*origin, "/"),
		originHost: originURL.Host,
		detector:   strings.TrimRight(*detector, "/"),
		policy:     policy,
		client: &http.Client{
			Timeout:   10 * time.Second,
			Transport: &http.Transport{DisableKeepAlives: true, DisableCompression: true},
			CheckRedirect: func(*http.Request, []*http.Request) error {
				return http.ErrUseLastResponse // relay redirects, never follow
			},
		},
	}
	fmt.Fprintln(os.Stderr, "firewall listening on 127.0.0.1:8080, origin", firewall.origin)
	if err := http.ListenAndServe("127.0.0.1:8080", firewall); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}

func (f *Firewall) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	target, err := parseTarget(r.RequestURI)
	if strings.SplitN(r.RequestURI, "?", 2)[0] == "/health" {
		w.Header().Set("Content-Type", "text/plain")
		io.WriteString(w, "ok\n")
		return
	}
	if err != nil {
		f.reject(w, err, nil)
		return
	}
	body, err := readBody(r, f.policy)
	if err != nil {
		f.reject(w, err, nil)
		return
	}
	inputs, err := inspectionInputs(r, target, body, f.policy)
	if err != nil {
		f.reject(w, err, nil)
		return
	}
	verdict := evaluate(f.policy, func(in []string) (int, bool) { return classify(f.detector, in) }, target.Path, inputs)
	if verdict.Rule != "" && f.policy.Mode != "log" {
		writeError(w, http.StatusForbidden, verdict.Rule, verdict)
		return
	}
	if patch := firstFailingPatch(f.policy.VirtualPatches, r.Method, target.Path, body); patch != "" {
		writeError(w, http.StatusForbidden, patch, verdict)
		return
	}
	f.forward(w, r, target, body, verdict)
}

// reject answers a validation failure. Oversized bodies close the connection
// so the server does not wait for the unread remainder.
func (f *Firewall) reject(w http.ResponseWriter, err error, verdict *Verdict) {
	var rerr *RequestError
	if !errors.As(err, &rerr) {
		rerr = errInvalid
	}
	if rerr.Status == http.StatusRequestEntityTooLarge {
		w.Header().Set("Connection", "close")
	}
	writeError(w, rerr.Status, rerr.Rule, verdict)
}

func writeError(w http.ResponseWriter, status int, rule string, verdict *Verdict) {
	header := w.Header()
	header.Set("Content-Type", "application/json")
	header.Set("X-WAF-Match", rule)
	if verdict != nil {
		verdict.apply(header)
	}
	body := fmt.Sprintf(`{"error":{"rule":%s}}`, strconv.Quote(rule))
	header.Set("Content-Length", strconv.Itoa(len(body)))
	w.WriteHeader(status)
	io.WriteString(w, body)
}

var hopByHop = map[string]bool{
	"Connection": true, "Keep-Alive": true, "Proxy-Authenticate": true,
	"Proxy-Authorization": true, "Te": true, "Trailer": true,
	"Transfer-Encoding": true, "Upgrade": true,
}

// cleanHeaders drops connection-specific headers, headers nominated by any
// Connection value, and every X-WAF-* header.
func cleanHeaders(in http.Header) http.Header {
	nominated := map[string]bool{}
	for _, value := range in.Values("Connection") {
		for _, name := range strings.Split(value, ",") {
			if name = strings.TrimSpace(name); name != "" {
				nominated[http.CanonicalHeaderKey(name)] = true
			}
		}
	}
	out := http.Header{}
	for name, values := range in {
		canonical := http.CanonicalHeaderKey(name)
		if hopByHop[canonical] || nominated[canonical] || strings.HasPrefix(strings.ToLower(name), "x-waf-") {
			continue
		}
		out[canonical] = append(out[canonical], values...)
	}
	return out
}

func (f *Firewall) forward(w http.ResponseWriter, r *http.Request, target *Target, body []byte, verdict *Verdict) {
	upstream, err := http.NewRequest(r.Method, f.origin, bytes.NewReader(body))
	if err != nil {
		writeError(w, http.StatusBadGateway, "origin_unavailable", verdict)
		return
	}
	// Send the request target exactly as received.
	upstream.URL.Opaque = target.RawPath
	upstream.URL.Path, upstream.URL.RawPath = "", ""
	upstream.URL.RawQuery = target.RawQuery
	upstream.URL.ForceQuery = target.HasQuery && target.RawQuery == ""
	upstream.Host = f.originHost
	upstream.Header = cleanHeaders(r.Header)
	upstream.Header.Add("Via", fmt.Sprintf("%d.%d course-waf", r.ProtoMajor, r.ProtoMinor))
	if _, ok := upstream.Header["User-Agent"]; !ok {
		upstream.Header["User-Agent"] = nil // do not invent a Go user agent
	}

	response, err := f.client.Do(upstream)
	if err != nil {
		writeError(w, http.StatusBadGateway, "origin_unavailable", verdict)
		return
	}
	defer response.Body.Close()
	var responseBody []byte
	if rules := f.policy.Response; rules != nil {
		responseBody, err = io.ReadAll(io.LimitReader(response.Body, rules.MaxBytes+1))
		if int64(len(responseBody)) > rules.MaxBytes {
			writeError(w, http.StatusBadGateway, "response_too_large", verdict)
			return
		}
	} else {
		responseBody, err = io.ReadAll(response.Body)
	}
	if err != nil {
		writeError(w, http.StatusBadGateway, "origin_unavailable", verdict)
		return
	}
	if rules := f.policy.Response; rules != nil && leaks(rules, responseBody) {
		writeError(w, http.StatusForbidden, "response_leak", verdict)
		return
	}

	header := w.Header()
	originLength := response.Header.Get("Content-Length")
	for name, values := range cleanHeaders(response.Header) {
		header[name] = values
	}
	header.Del("Content-Length")
	switch response.StatusCode {
	case http.StatusNoContent:
	case http.StatusNotModified:
		if _, err := strconv.ParseUint(originLength, 10, 63); err == nil {
			header.Set("Content-Length", originLength)
		}
	default:
		header.Set("Content-Length", strconv.Itoa(len(responseBody)))
	}
	if _, ok := header["Content-Type"]; !ok {
		header["Content-Type"] = nil // disable content sniffing
	}
	verdict.apply(header)
	if verdict.Rule != "" {
		header.Set("X-WAF-Match", verdict.Rule) // log mode
	}
	w.WriteHeader(response.StatusCode)
	w.Write(responseBody)
}

// leaks reports whether a deny pattern matches the body text (invalid UTF-8
// replaced) or, for valid JSON, any decoded string or key at any depth.
func leaks(rules *ResponseRules, body []byte) bool {
	candidates := []string{strings.ToValidUTF8(string(body), "�")}
	if value, err := parseJSON(body); err == nil {
		candidates = append(candidates, value.strings(true)...)
	}
	for _, pattern := range rules.patterns {
		for _, candidate := range candidates {
			if pattern.MatchString(candidate) {
				return true
			}
		}
	}
	return false
}
