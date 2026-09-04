package main

import (
	"encoding/json"
	"fmt"
	"os"
	"strings"
)

const (
	// maxTurns is a safety net against a model that never stops calling tools. Real tasks need far fewer.
	maxTurns = 200
	// maxSubagentDepth stops a forked skill that keeps forking itself.
	maxSubagentDepth = 3
)

// Agent is the agent loop: send the conversation to the model, run whatever
// tools it asks for, send back their results, and repeat until it answers in
// plain text.
type Agent struct {
	chat         *ChatClient
	tools        *Tools
	skills       *Skills
	systemPrompt string // "" when there's nothing to say beyond the tools
	toolSpecs    []any
}

func newAgent(chat *ChatClient, tools *Tools, skills *Skills, systemPrompt string) *Agent {
	specs := tools.specifications()
	if !skills.isEmpty() {
		specs = append(specs, functionSpec("Skill", "Load a skill's instructions into the conversation",
			object{
				{"name", stringProperty("The name of the skill to use")},
				{"args", stringProperty("Optional arguments for the skill")},
			},
			"name"))
	}
	return &Agent{chat: chat, tools: tools, skills: skills, systemPrompt: systemPrompt, toolSpecs: specs}
}

// newConversation starts a conversation with the system prompt, if there is one.
func (a *Agent) newConversation() []object {
	messages := []object{}
	if a.systemPrompt != "" {
		messages = append(messages, object{{"role", "system"}, {"content", a.systemPrompt}})
	}
	return messages
}

func addUserMessage(messages *[]object, content string) {
	*messages = append(*messages, object{{"role", "user"}, {"content", content}})
}

func (a *Agent) run(messages *[]object) (string, error) {
	return a.runAt(messages, 0)
}

func (a *Agent) runAt(messages *[]object, depth int) (string, error) {
	for turn := 0; turn < maxTurns; turn++ {
		reply, err := a.chat.complete(*messages, a.toolSpecs)
		if err != nil {
			return "", err
		}
		fields := members(reply)
		content, hasContent := fields["content"]
		if !hasContent {
			content = json.RawMessage("null")
		}

		// Keep the assistant's turn exactly as needed for the next request: its
		// text, and its tool calls, which the tool results below refer back to.
		assistant := object{{"role", "assistant"}, {"content", content}}
		toolCalls := elements(fields["tool_calls"])
		if len(toolCalls) == 0 {
			*messages = append(*messages, assistant)
			return textOf(content), nil
		}
		assistant = append(assistant, member{"tool_calls", fields["tool_calls"]})
		*messages = append(*messages, assistant)

		for _, call := range toolCalls {
			function := field(call, "function")
			name := asText(field(function, "name"))
			fmt.Fprintln(os.Stderr, "[tool] "+name+" "+asText(field(function, "arguments")))
			result := a.execute(name, asTextOr(field(function, "arguments"), ""), depth)
			*messages = append(*messages, object{
				{"role", "tool"},
				{"tool_call_id", asText(field(call, "id"))},
				{"content", result},
			})
		}
	}
	return "", fmt.Errorf("the model was still calling tools after %d turns", maxTurns)
}

// execute runs one tool call. Failures go back to the model as the tool's
// result, so it can see what went wrong and try something else.
func (a *Agent) execute(name, rawArguments string, depth int) string {
	result, err := a.tryExecute(name, rawArguments, depth)
	if err != nil {
		return "Error: " + err.Error()
	}
	return result
}

func (a *Agent) tryExecute(name, rawArguments string, depth int) (string, error) {
	var arguments map[string]json.RawMessage
	if !javaIsBlank(rawArguments) {
		parsed, err := readTree(rawArguments)
		if err != nil {
			return "", err
		}
		arguments = members(parsed)
	}
	if strings.EqualFold(name, "Skill") {
		requested, err := text(arguments, "name")
		if err != nil {
			return "", err
		}
		return a.invokeSkill(requested, asTextOr(arguments["args"], ""), depth)
	}
	result, ok, err := a.tools.run(name, arguments)
	if err != nil {
		return "", err
	}
	if !ok {
		return "Error: unknown tool " + name, nil
	}
	return result, nil
}

// invokeSkill is the Skill tool. An ordinary skill's instructions come back as
// the result, and the model follows them. A forked skill runs in a subagent
// instead: a fresh conversation that starts from the skill's instructions
// alone. Only its answer comes back.
func (a *Agent) invokeSkill(requested, arguments string, depth int) (string, error) {
	skill := a.skills.find(strings.TrimPrefix(requested, "/"))
	if skill == nil || !skill.modelInvocable {
		return "Error: no skill named " + requested, nil
	}
	if !skill.forked {
		return skill.instructions(arguments), nil
	}
	if depth >= maxSubagentDepth {
		return "Error: skills are nested too deeply to fork another subagent", nil
	}
	answer, err := a.runSubagent(skill, arguments, depth+1)
	if err != nil {
		return "", err
	}
	return "Skill " + skill.name + " ran in a separate context and returned: " + answer, nil
}

// runSubagent is a second run of the loop with a conversation of its own. It
// never sees the conversation that started it.
func (a *Agent) runSubagent(skill *Skill, arguments string, depth int) (string, error) {
	messages := a.newConversation()
	addUserMessage(&messages, skill.instructions(arguments))
	return a.runAt(&messages, depth)
}

// textOf reads message content, which is usually a string but may be a list of parts.
func textOf(content json.RawMessage) string {
	switch kind(content) {
	case 0, 'n':
		return ""
	case '[':
		var text strings.Builder
		for _, part := range elements(content) {
			text.WriteString(asTextOr(field(part, "text"), ""))
		}
		return text.String()
	}
	return asText(content)
}
