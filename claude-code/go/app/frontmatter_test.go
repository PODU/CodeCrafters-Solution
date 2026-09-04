package main

import "testing"

func TestFrontmatterValues(t *testing.T) {
	text := "\uFEFF---\r\n" +
		"name: apple\r\n" +
		"description: Plain value # a comment\r\n" +
		"double: \"line\\none \\\"q\\\" \\t\\\\\" trailing\r\n" +
		"single: 'it''s here'\r\n" +
		"wrapped: first part\r\n" +
		"  second part\r\n" +
		"\r\n" +
		"  third part\r\n" +
		"quotedWrap: \"a\r\n" +
		"  b\"\r\n" +
		"literal: |\r\n" +
		"  one\r\n" +
		"    two\r\n" +
		"  three\r\n" +
		"folded: >\r\n" +
		"  one\r\n" +
		"  two\r\n" +
		"\r\n" +
		"  three\r\n" +
		"# comment: ignored\r\n" +
		"  stray: ignored\r\n" +
		"context: fork\r\n" +
		"---\r\n" +
		"\r\n" +
		"Body line 1\r\n" +
		"Body line 2\r\n\r\n"

	parsed := parseFrontmatter(text)
	want := map[string]string{
		"name":        "apple",
		"description": "Plain value",
		"double":      "line\none \"q\" \t\\",
		"single":      "it's here",
		"wrapped":     "first part second part third part",
		"quotedWrap":  "a b",
		"literal":     "one\n  two\nthree",
		"folded":      "one two\n three",
		"context":     "fork",
	}
	for key, value := range want {
		if got := parsed.fields[key]; got != value {
			t.Errorf("%s = %q, want %q", key, got, value)
		}
	}
	if len(parsed.fields) != len(want) {
		t.Errorf("fields = %q, want only %d keys", parsed.fields, len(want))
	}
	if parsed.body != "Body line 1\nBody line 2" {
		t.Errorf("body = %q", parsed.body)
	}
}

func TestFrontmatterAbsentOrUnterminated(t *testing.T) {
	for _, text := range []string{"  just a body\n", "---\nname: x\nno end\n"} {
		parsed := parseFrontmatter(text)
		if len(parsed.fields) != 0 {
			t.Errorf("%q: fields = %q, want none", text, parsed.fields)
		}
		if want := javaStrip(text); parsed.body != want {
			t.Errorf("%q: body = %q, want %q", text, parsed.body, want)
		}
	}
}

func TestFrontmatterBlockScalarWithLeadingBlank(t *testing.T) {
	parsed := parseFrontmatter("---\nkey: |\n\n   a\n   b\nother: x\n---\nbody")
	if got := parsed.fields["key"]; got != "a\nb" {
		t.Errorf("key = %q", got)
	}
	if got := parsed.fields["other"]; got != "x" {
		t.Errorf("other = %q", got)
	}
}
