package main

import (
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
)

// Skills are folders under .claude/skills/, each holding a SKILL.md with YAML
// frontmatter (name, description, ...) and a body of instructions.
// https://agentskills.io/specification
type Skills struct {
	ordered []*Skill
	byName  map[string]*Skill
}

// Skill is one skill. folder is how the skill's files are named in messages:
// relative to the working directory when possible, like ".claude/skills/apple".
type Skill struct {
	name           string
	description    string
	body           string
	folder         string
	forked         bool
	modelInvocable bool
}

// instructions is the body as the model gets it: the skill's location first, so
// relative paths in it make sense.
func (s *Skill) instructions(arguments string) string {
	return "Skill: " + s.name + " (located at " + s.folder + ")\n" +
		"Paths in the instructions below are relative to that folder.\n\n" +
		substitute(s.body, arguments)
}

// Expansion is the result of expanding the slash commands at the start of a prompt.
type Expansion struct {
	skills    []*Skill
	arguments string
}

func newSkills() *Skills {
	return &Skills{byName: map[string]*Skill{}}
}

func (s *Skills) add(skill *Skill) {
	s.ordered = append(s.ordered, skill)
	s.byName[skill.name] = skill
}

// discoverSkills finds the skills under <workingDirectory>/.claude/skills, sorted by folder name.
func discoverSkills(workingDirectory string) (*Skills, error) {
	skills := newSkills()
	root := filepath.Join(workingDirectory, ".claude", "skills")
	if info, err := os.Stat(root); err != nil || !info.IsDir() {
		return skills, nil
	}
	entries, err := os.ReadDir(root) // sorted by name
	if err != nil {
		return nil, err
	}
	for _, entry := range entries {
		folder := filepath.Join(root, entry.Name())
		file := filepath.Join(folder, "SKILL.md")
		if info, err := os.Stat(file); err != nil || !info.Mode().IsRegular() {
			continue
		}
		text, err := readUTF8(file)
		if err != nil {
			return nil, err
		}
		parsed := parseFrontmatter(text)
		// The standard says name must match the folder. If they disagree, the folder wins,
		// since that's what a /command refers to.
		name := entry.Name()
		location := folder
		if relative, err := filepath.Rel(workingDirectory, folder); err == nil && !strings.HasPrefix(relative, "..") {
			location = filepath.ToSlash(relative)
		}
		skills.add(&Skill{
			name:           name,
			description:    parsed.fields["description"],
			body:           parsed.body,
			folder:         location,
			forked:         strings.EqualFold("fork", parsed.fields["context"]),
			modelInvocable: !strings.EqualFold("true", parsed.fields["disable-model-invocation"]),
		})
	}
	return skills, nil
}

func (s *Skills) isEmpty() bool { return len(s.ordered) == 0 }

func (s *Skills) find(name string) *Skill { return s.byName[name] }

// catalog is the list for the system prompt: names and descriptions only, never the bodies.
func (s *Skills) catalog() string {
	var text strings.Builder
	text.WriteString("You have access to the following skills:\n\n")
	for _, skill := range s.ordered {
		if skill.modelInvocable {
			text.WriteString("- " + skill.name + ": " + skill.description + "\n")
		}
	}
	text.WriteString("\nIf a skill matches the user's request, call the Skill tool with its name\n")
	text.WriteString("and follow the instructions it returns.")
	return text.String()
}

// Java's \S and \s, which are ASCII-only (Go's \s lacks \x0B).
var (
	token      = regexp.MustCompile(`[^ \t\n\x0B\f\r]+`)
	whitespace = regexp.MustCompile(`[ \t\n\x0B\f\r]+`)
)

// expand expands "/apple /grape 4127". Every leading token naming a skill is
// expanded. The first token that doesn't, and everything after it, is the
// argument text for all of them. A forked skill runs on its own, so it only
// expands as the first and only skill.
func (s *Skills) expand(prompt string) Expansion {
	var expanded []*Skill
	argumentsStart := len(prompt)
	for _, location := range token.FindAllStringIndex(prompt, -1) {
		word := prompt[location[0]:location[1]]
		var skill *Skill
		if strings.HasPrefix(word, "/") {
			skill = s.byName[word[1:]]
		}
		stacksWithPrevious := len(expanded) == 0 || (skill != nil && !skill.forked && !expanded[0].forked)
		if skill == nil || !stacksWithPrevious {
			argumentsStart = location[0]
			break
		}
		expanded = append(expanded, skill)
	}
	if len(expanded) == 0 {
		return Expansion{nil, prompt}
	}
	return Expansion{expanded, javaStrip(prompt[argumentsStart:])}
}

var placeholder = regexp.MustCompile(`\$ARGUMENTS\[(\d+)]|\$ARGUMENTS|\$(\d+)`)

// substitute fills in $ARGUMENTS (the whole argument text), and $ARGUMENTS[n]
// or $n (one whitespace-separated argument, counting from 0). Missing ones
// become "". A body without placeholders still sees its arguments, appended at
// the end, as Claude Code does.
func substitute(body, arguments string) string {
	var words []string
	if !javaIsBlank(arguments) {
		words = whitespace.Split(javaStrip(arguments), -1)
		for len(words) > 0 && words[len(words)-1] == "" { // Java's split drops trailing empty strings
			words = words[:len(words)-1]
		}
	}
	matches := placeholder.FindAllStringSubmatchIndex(body, -1)
	if len(matches) == 0 {
		if javaIsBlank(arguments) {
			return body
		}
		return body + "\n\nARGUMENTS: " + arguments
	}
	var out strings.Builder
	last := 0
	for _, m := range matches {
		out.WriteString(body[last:m[0]])
		index := ""
		if m[2] >= 0 {
			index = body[m[2]:m[3]]
		} else if m[4] >= 0 {
			index = body[m[4]:m[5]]
		}
		value := arguments
		if m[2] >= 0 || m[4] >= 0 {
			value = ""
			if len(index) <= 6 {
				if n, err := strconv.Atoi(index); err == nil && n < len(words) {
					value = words[n]
				}
			}
		}
		out.WriteString(value)
		last = m[1]
	}
	out.WriteString(body[last:])
	return out.String()
}
