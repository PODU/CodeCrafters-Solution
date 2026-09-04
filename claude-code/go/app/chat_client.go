package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"strings"
	"time"
)

// ChatClient talks to an OpenAI-compatible chat completions endpoint (OpenRouter by default).
// https://openrouter.ai/docs/api/api-reference/chat/create-a-chat-completion
type ChatClient struct {
	http     *http.Client
	endpoint string
	apiKey   string
}

const (
	model    = "anthropic/claude-haiku-4.5"
	attempts = 3
)

func newChatClient(baseURL, apiKey string) *ChatClient {
	transport := http.DefaultTransport.(*http.Transport).Clone()
	transport.Proxy = nil
	transport.DialContext = (&net.Dialer{Timeout: 20 * time.Second}).DialContext
	return &ChatClient{
		http: &http.Client{
			Transport:     transport,
			Timeout:       3 * time.Minute,
			CheckRedirect: neverRedirect,
		},
		endpoint: strings.TrimRight(baseURL, "/") + "/chat/completions",
		apiKey:   apiKey,
	}
}

func neverRedirect(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }

// complete sends the conversation so far and returns the assistant's next message.
func (c *ChatClient) complete(messages []object, tools []any) (json.RawMessage, error) {
	body := object{{"model", model}, {"messages", messages}}
	if len(tools) > 0 {
		body = append(body, member{"tools", tools})
	}
	payload, err := encodeJSON(body)
	if err != nil {
		return nil, err
	}

	var lastFailure error
	for attempt := 1; attempt <= attempts; attempt++ {
		request, err := http.NewRequest(http.MethodPost, c.endpoint, bytes.NewReader(payload))
		if err != nil {
			return nil, err
		}
		request.Header.Set("Authorization", "Bearer "+c.apiKey)
		request.Header.Set("Content-Type", "application/json")

		response, err := c.http.Do(request)
		if err != nil {
			return nil, err
		}
		data, err := io.ReadAll(response.Body)
		response.Body.Close()
		if err != nil {
			return nil, err
		}
		status := response.StatusCode
		// Rate limits and server hiccups are worth another try. Anything else is our mistake.
		if status == 429 || status >= 500 {
			lastFailure = fmt.Errorf("model request failed with HTTP %d: %s", status, data)
			time.Sleep(time.Duration(attempt) * time.Second)
			continue
		}
		if status != 200 {
			return nil, fmt.Errorf("model request failed with HTTP %d: %s", status, data)
		}
		reply, err := readTree(string(data))
		if err != nil {
			return nil, err
		}
		fields := members(reply)
		// OpenRouter can report an error inside a 200 response.
		if failure, ok := fields["error"]; ok && kind(failure) != 'n' {
			return nil, errors.New("model returned an error: " + compactJSON(failure))
		}
		choices := elements(fields["choices"])
		if len(choices) == 0 {
			return nil, errors.New("model response has no choices: " + string(data))
		}
		return field(choices[0], "message"), nil
	}
	return nil, lastFailure
}
