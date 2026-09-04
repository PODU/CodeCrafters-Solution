package main

// Course-supplied transport (ported from the Java LSPClient); pass JSON using your existing JSON library.

import (
	"context"
	"errors"
	"io"
	"net/http"
	"os"
	"strings"
	"time"
)

type LSPClient struct {
	url    string
	client *http.Client
}

func NewLSPClient() (*LSPClient, error) {
	url, ok := os.LookupEnv("CODECRAFTERS_LSP_URL")
	if !ok {
		return nil, errors.New("Run with the course LSP transport")
	}
	transport := http.DefaultTransport.(*http.Transport).Clone()
	transport.Proxy = nil
	return &LSPClient{
		url: url,
		client: &http.Client{
			Transport:     transport,
			CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
		},
	}, nil
}

func (c *LSPClient) Call(action, json string) (string, error) {
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	request, err := http.NewRequestWithContext(ctx, http.MethodPost, c.url+"/"+action, strings.NewReader(json))
	if err != nil {
		return "", err
	}
	request.Header.Set("Content-Type", "application/json")
	response, err := c.client.Do(request)
	if err != nil {
		return "", err
	}
	defer response.Body.Close()
	body, err := io.ReadAll(response.Body)
	if err != nil {
		return "", err
	}
	if response.StatusCode != 200 {
		return "", errors.New(string(body))
	}
	return string(body), nil
}
