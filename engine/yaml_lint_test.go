package main

import (
	"context"
	"encoding/json"
	"strings"
	"testing"
	"unicode/utf8"

	"github.com/vibecodingworks/macubernetes/engine/pb"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
)

func lintRPC(t *testing.T, src string) yamlDiagnostic {
	t.Helper()
	// No profile, active session or Kubernetes client.
	s := &server{token: "test"}
	reply, err := s.Call(t.Context(), testRequest(t, "lintYAML", map[string]string{"yaml": src}))
	if err != nil || reply.Error != "" {
		t.Fatal("lint RPC did not return a structured result")
	}
	if strings.Contains(reply.Payload, "canary") {
		t.Fatal("source text exposed")
	}
	var result yamlDiagnostic
	var fields map[string]any
	if json.Unmarshal([]byte(reply.Payload), &result) != nil || json.Unmarshal([]byte(reply.Payload), &fields) != nil ||
		len(fields) != 3 || fields["message"] == nil || fields["line"] == nil || fields["column"] == nil {
		t.Fatal("invalid diagnostic contract")
	}
	if result.Message != "" {
		lines := strings.Split(yamlLineBreaks.Replace(src), "\n")
		if result.Line < 1 || result.Line > len(lines) || result.Column < 1 || result.Column > utf8.RuneCountInString(lines[result.Line-1])+1 {
			t.Fatal("position outside editor", result.Line, result.Column)
		}
	}
	return result
}

func TestLintYAMLValid(t *testing.T) {
	for _, src := range []string{
		"apiVersion: apps/v1\nkind: Deployment\nmetadata:\n  name: sample\nspec:\n  replicas: 3\n",
		"# comment\n---\nkind: Pod\nspec:\n  containers:\n  - name: demo\n    args: [a, b]\n...\n",
		"data:\n  code: |\n    ---\n    key: one\n    key: two\n    ...\n",
		"defaults: &base {replicas: 2}\nspec: *base",
		"x: {a: 1}\ny: {a: 2}\n",
		"key: !!str true\nvalue: 0.125\n",
		"{}",
		"{\"kind\":\"Service\",\"metadata\":{\"name\":\"demo\"}}",
		"\ufeffa: 1\r\nb: 2\r\n",
		"a: 2\n#" + strings.Repeat(" ", maxMutationBytes-6),
	} {
		if got := lintRPC(t, src); got != (yamlDiagnostic{}) {
			t.Fatal("unexpected diagnostic", got)
		}
	}
}

func TestLintYAMLDiagnostics(t *testing.T) {
	for _, tc := range []struct {
		label, src, want string
		line, col        int
	}{
		{"empty", "", yamlOneObject, 1, 1},
		{"comment", "# canary", yamlOneObject, 1, 1},
		{"sequence", "- name: canary", yamlOneObject, 1, 1},
		{"scalar", "canary", yamlOneObject, 1, 1},
		{"duplicate", "metadata:\n  canary: a\n  canary: b\n", yamlDuplicate, 3, 3},
		{"nested duplicate", "spec:\n  template: one\n  template:\n    field: canary", yamlDuplicate, 3, 3},
		{"resolved duplicate", "data:\n  no: canary\n  false: other", yamlDuplicate, 3, 3},
		{"json collision", "true: canary\n\"true\": other", yamlDuplicate, 1, 1},
		{"duplicate crlf", "meta:\r\n  label: a\r\n  label: b", yamlDuplicate, 3, 3},
		{"indent", "spec:\n  replicas: 2\n template: canary\n", "缩进", 3, 2},
		{"extra indent", "spec:\n  replicas: 2\n   template: canary\n", "冒号", 3, 4},
		{"tab", "spec:\n  \tname: canary", "制表符", 2, 3},
		{"missing colon", "spec:\n  name\n  key: canary", "冒号", 2, 7},
		{"open list", "spec:\n  field: [canary,2\n", "括号", 2, 3},
		{"quote", "name: canary\nspec: 'open", "引号", 2, 1},
		{"escape", "name: canary\nspec: \"\\q\"", "转义", 2, 1},
		{"multi", "a: 1\n---\nb: 2\n", yamlOneDocument, 2, 1},
		{"multi with head", "# comment\n---\na: 1\n--- # canary\nb: 2\n", yamlOneDocument, 4, 1},
		{"trailing delimiter", "a: 1\n---\n", yamlOneDocument, 2, 1},
		{"malformed second", "x: 1\n---\ny: [canary", yamlOneDocument, 2, 1},
		{"unknown anchor", "a: *canary", "锚点", 1, 1},
		{"recursive alias", "a: &canary [*canary]", "锚点", 1, 1},
		{"complex key", "? [a,b]\n: canary", yamlInvalid, 1, 1},
		{"bad number", "a: .inf", yamlInvalid, 1, 1},
		{"huge", "k: " + strings.Repeat("界", maxMutationBytes/3), yamlTooLarge, 1, 1},
		{"nested", "a: " + strings.Repeat("[", 80) + "0" + strings.Repeat("]", 80), yamlTooComplex, 1, 1},
		{"alias expansion", "a: &canary abc\nb: [" + strings.Repeat("*canary,", 34) + "]", yamlTooComplex, 1, 1},
		{"alias bytes", "a: &x " + strings.Repeat("s", 400000) + "\nb: [*x,*x,*x]", yamlTooComplex, 1, 1},
	} {
		t.Run(tc.label, func(t *testing.T) {
			d := lintRPC(t, tc.src)
			if d.Line != tc.line || d.Column != tc.col || !strings.Contains(d.Message, tc.want) {
				t.Fatal("unexpected diagnostic", d)
			}
		})
	}
}

func TestLintYAMLEnvelope(t *testing.T) {
	s := &server{token: "test"}
	in := &pb.Request{Command: "lintYAML"}
	if _, err := s.Call(t.Context(), in); status.Code(err) != codes.Unauthenticated {
		t.Fatal("missing auth")
	}
	in.Token = "test"
	for _, raw := range []string{`{"yaml":null}`, `{"yaml":["canary"]}`, `{"yaml":"canary`, `{}`} {
		in.Payload = raw
		reply, err := s.Call(t.Context(), in)
		var diag yamlDiagnostic
		if err != nil || reply.Error != "" || strings.Contains(reply.Payload, "canary") || json.Unmarshal([]byte(reply.Payload), &diag) != nil || diag.Message == "" || diag.Line != 1 || diag.Column != 1 {
			t.Fatal("invalid payload did not fail closed")
		}
	}
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if lintYAML(ctx, `{"yaml":"a: 1"}`).Message == "" {
		t.Fatal("cancelled request reported lint success")
	}
}

func TestLintYAMLResourceLimits(t *testing.T) {
	for _, tc := range []struct{ label, source, want string }{
		{"exact byte limit", "value: " + strings.Repeat("x", maxMutationBytes-7), ""},
		{"beyond byte limit", "value: " + strings.Repeat("x", maxMutationBytes-6), yamlTooLarge},
		{"parser depth", "x: " + strings.Repeat("[", 10050), yamlTooComplex},
		{"node budget", "x: [" + strings.Repeat("1,", 65535) + "2]", yamlTooComplex},
		{"tagged aliases", "blob: &a !!binary YWJj\ncopy: *a\n", yamlTooComplex},
		{"kubernetes scalar collision", "1: a\n1.0: b\n", yamlDuplicate},
		{"quoted separator", "canary: '---'\nmessage: \"ok!\"\nbase: &p [one]\ncopy: *p", ""},
	} {
		t.Run(tc.label, func(t *testing.T) {
			if got := lintRPC(t, tc.source); got.Message != tc.want {
				t.Fatal("unexpected resource result", got)
			}
		})
	}
}
