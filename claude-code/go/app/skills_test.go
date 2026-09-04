package main

import (
	"os"
	"path/filepath"
	"reflect"
	"testing"
)

func TestSubstitute(t *testing.T) {
	tests := []struct{ body, arguments, want string }{
		{"Deploy $ARGUMENTS now", "staging eu-west", "Deploy staging eu-west now"},
		{"$ARGUMENTS[0] then $ARGUMENTS[1]", "a  b", "a then b"},
		{"$0-$1-$2", " x y ", "x-y-"},
		{"$ARGUMENTS[9999999]|$12345678", "a", "|"},
		{"cost: $5 and $ARGUMENTSX", "z", "cost:  and zX"},
		{"No placeholders", "4127", "No placeholders\n\nARGUMENTS: 4127"},
		{"No placeholders", "  ", "No placeholders"},
		{"Literal $ARGUMENTS", `a\b $1`, `Literal a\b $1`},
	}
	for _, test := range tests {
		if got := substitute(test.body, test.arguments); got != test.want {
			t.Errorf("substitute(%q, %q) = %q, want %q", test.body, test.arguments, got, test.want)
		}
	}
}

func testSkills() *Skills {
	skills := newSkills()
	skills.add(&Skill{name: "apple", body: "Apple $0", folder: ".claude/skills/apple", modelInvocable: true})
	skills.add(&Skill{name: "grape", body: "Grape $ARGUMENTS", folder: ".claude/skills/grape", modelInvocable: true})
	skills.add(&Skill{name: "fork", body: "Fork", folder: ".claude/skills/fork", forked: true, modelInvocable: true})
	return skills
}

func names(expansion Expansion) []string {
	var result []string
	for _, skill := range expansion.skills {
		result = append(result, skill.name)
	}
	return result
}

func TestExpand(t *testing.T) {
	skills := testSkills()
	tests := []struct {
		prompt    string
		skills    []string
		arguments string
	}{
		{"/apple /grape 4127", []string{"apple", "grape"}, "4127"},
		{"/apple\t/grape   x  /apple y ", []string{"apple", "grape"}, "x  /apple y"},
		{"/apple", []string{"apple"}, ""},
		{"/fork /apple z", []string{"fork"}, "/apple z"},
		{"/apple /fork z", []string{"apple"}, "/fork z"},
		{"/unknown /apple", nil, "/unknown /apple"},
		{"hello /apple", nil, "hello /apple"},
	}
	for _, test := range tests {
		expansion := skills.expand(test.prompt)
		if got := names(expansion); !reflect.DeepEqual(got, test.skills) {
			t.Errorf("expand(%q) skills = %v, want %v", test.prompt, got, test.skills)
		}
		if expansion.arguments != test.arguments {
			t.Errorf("expand(%q) arguments = %q, want %q", test.prompt, expansion.arguments, test.arguments)
		}
	}
}

func TestInstructions(t *testing.T) {
	got := testSkills().find("apple").instructions("red green")
	want := "Skill: apple (located at .claude/skills/apple)\n" +
		"Paths in the instructions below are relative to that folder.\n\n" +
		"Apple red"
	if got != want {
		t.Errorf("instructions = %q, want %q", got, want)
	}
}

func TestDiscoverAndCatalog(t *testing.T) {
	dir := t.TempDir()
	write := func(name, text string) {
		folder := filepath.Join(dir, ".claude", "skills", name)
		if err := os.MkdirAll(folder, 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(folder, "SKILL.md"), []byte(text), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	write("zeta", "---\nname: other\ndescription: Last one\ncontext: Fork\n---\nZ")
	write("alpha", "---\ndescription: First one\n---\nA")
	write("hidden", "---\ndescription: Secret\ndisable-model-invocation: TRUE\n---\nH")
	if err := os.MkdirAll(filepath.Join(dir, ".claude", "skills", "empty"), 0o755); err != nil {
		t.Fatal(err)
	}

	skills, err := discoverSkills(dir)
	if err != nil {
		t.Fatal(err)
	}
	zeta := skills.find("zeta")
	if zeta == nil || !zeta.forked || zeta.folder != ".claude/skills/zeta" {
		t.Fatalf("zeta = %+v", zeta)
	}
	if hidden := skills.find("hidden"); hidden == nil || hidden.modelInvocable {
		t.Fatalf("hidden = %+v", hidden)
	}
	if skills.find("empty") != nil {
		t.Fatal("a folder without SKILL.md is not a skill")
	}
	want := "You have access to the following skills:\n\n" +
		"- alpha: First one\n" +
		"- zeta: Last one\n" +
		"\nIf a skill matches the user's request, call the Skill tool with its name\n" +
		"and follow the instructions it returns."
	if got := skills.catalog(); got != want {
		t.Errorf("catalog = %q, want %q", got, want)
	}
}
