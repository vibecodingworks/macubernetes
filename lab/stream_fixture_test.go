package main

import (
	"bytes"
	"io"
	"strings"
	"testing"
)

func TestSimulatedShell(t *testing.T) {
	var out bytes.Buffer
	input := "hello\rpwd\nwhoami\r\nhelp\runknown |> test\r" + strings.Repeat("x", 300) + "\rhel\x7fllo\rexit\r"
	simulatedShell(strings.NewReader(input), &out)
	for _, part := range []string{"Macubernetes Lab", "/workspace", "\r\nlab\r\n", "logout"} {
		if !strings.Contains(out.String(), part) {
			t.Fatalf("missing fixture reply %q", part)
		}
	}
	if strings.Count(out.String(), "Hello from Macubernetes Lab") != 2 || strings.Count(out.String(), "Type help") != 2 {
		t.Fatalf("unexpected lab responses: %q", out.String())
	}
}

func TestSimulatedForward(t *testing.T) {
	for input, want := range map[string]string{
		"ping": "pong", "GET / HTTP/1.1\r\nHost: sample.invalid\r\n\r\n": "Macubernetes Lab\n",
		"POST": "", "GET /": "", "GET " + strings.Repeat("x", 8200) + "\r\n\r\n": "",
	} {
		var out bytes.Buffer
		answerLabPort(struct {
			io.Reader
			io.Writer
		}{strings.NewReader(input), &out})
		if !strings.HasSuffix(out.String(), want) || (want == "" && out.Len() != 0) {
			t.Fatalf("unexpected forward response %q", out.String())
		}
	}
}
