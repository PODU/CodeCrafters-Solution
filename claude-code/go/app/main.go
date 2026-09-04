package main

import (
	"fmt"
	"os"
	"strings"
	"syscall"
)

const lspGuidance = "Use LSP for code navigation. Tool positions are one-based UTF-16.\n" +
	"Edit files with Write so the language server sees changes."

// ./your_program.sh -p "<prompt>"
func main() {
	args := os.Args[1:]
	if len(args) < 2 || args[0] != "-p" {
		fmt.Fprintln(os.Stderr, "Usage: program -p <prompt>")
		os.Exit(1)
	}
	prompt := args[1]

	apiKey := os.Getenv("OPENROUTER_API_KEY")
	baseURL := os.Getenv("OPENROUTER_BASE_URL")
	if baseURL == "" {
		baseURL = "https://openrouter.ai/api/v1"
	}
	if apiKey == "" {
		fmt.Fprintln(os.Stderr, "OPENROUTER_API_KEY is not set")
		os.Exit(1)
	}

	result, err := start(baseURL, apiKey, prompt)
	if err != nil {
		fmt.Fprintln(os.Stderr, "Error: "+err.Error())
		os.Exit(1)
	}
	os.Stdout.WriteString(result)
}

func start(baseURL, apiKey, prompt string) (string, error) {
	// The real current directory, without symlinks, as Java's Path.of("").toAbsolutePath() gives it.
	workingDirectory, err := syscall.Getwd()
	if err != nil {
		return "", err
	}

	// Everything the model is told about up front has to be ready before the first request,
	// including the language server's configuration.
	languageServer, err := connectLanguageServer()
	if err != nil {
		return "", err
	}
	skills, err := discoverSkills(workingDirectory)
	if err != nil {
		return "", err
	}

	var systemParts []string
	if !skills.isEmpty() {
		systemParts = append(systemParts, skills.catalog())
	}
	if languageServer != nil {
		systemParts = append(systemParts, lspGuidance)
	}
	systemPrompt := strings.Join(systemParts, "\n\n") // "" when there's nothing to say

	tools := newTools(workingDirectory, languageServer)
	agent := newAgent(newChatClient(baseURL, apiKey), tools, skills, systemPrompt)
	return answer(agent, skills, prompt)
}

// answer runs the prompt. A prompt starting with /name invokes skills directly.
// Their instructions replace the prompt, one user message per skill. A forked
// skill runs in a subagent, and its answer is the answer.
func answer(agent *Agent, skills *Skills, prompt string) (string, error) {
	expansion := skills.expand(javaStrip(prompt))
	if len(expansion.skills) == 0 {
		messages := agent.newConversation()
		addUserMessage(&messages, prompt)
		return agent.run(&messages)
	}
	first := expansion.skills[0]
	if first.forked {
		return agent.runSubagent(first, expansion.arguments, 1)
	}
	messages := agent.newConversation()
	for _, skill := range expansion.skills {
		addUserMessage(&messages, skill.instructions(expansion.arguments))
	}
	return agent.run(&messages)
}
