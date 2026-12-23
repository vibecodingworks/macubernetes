package main

import (
	"context"
	"io"
	"strings"
	"testing"
	"testing/iotest"
	"unicode/utf8"
)

func TestLogControlFiltering(t *testing.T) {
	for _, tc := range []struct{ label, input, want string }{
		{"sgr", "\x1b[1;32m中文\x1b[0m \x1b[38;2;3;4;5;48;5;253mRGB\x1b[m", "\x1b[1;32m中文\x1b[0m \x1b[38;2;3;4;5;48;5;253mRGB\x1b[m"},
		{"invalid-sgr", "a\x1b[8mb\x1b[38;5;256mc\x1b[38;2;2md\x1b[?25me\x1b[1;;31mf", "abcdef"},
		{"csi", "\x1b[2J\x1b[?25lOK\x1b[H\x1b[1000D!", "OK!"},
		{"osc", "\x1b]8;;https://hidden.invalid\x1b\\link\x1b]8;;\a\x1b]52;c;hidden\a", "link"},
		{"dcs", "\x1bPqhidden\x1b\\123\x1b_hidden\x1b\\456", "123456"},
		{"across-lines", "abc\x1b]52;bad\nmore\x1b\\ok\n", "abc\nok\n"},
		{"c1", "\u009d52;hidden\u009c\u009b2Jtext\u009b96mok\u009b0m", "text\x1b[96mok\x1b[0m"},
		{"controls", "\x00x\b\t\rz\u202e\u2028\u200b\x7f\ufeff\xff\xe2", "x\tz"},
		{"hidden-token", "to\x1b[33mke\x1b[0mn=hidden\n", redacted + "\n"},
		{"hidden-password", "pass\x1b]52;ignored\x07word: hidden\n", redacted + "\n"},
		{"hidden-bearer", "INFO \x1b[31mbea\x1b[0mrer hidden\n", redacted + "\n"},
		{"color-boundary", "INFO\x1b[0mBearer hidden\n", redacted + "\n"},
		{"pem", "-----BEGIN \x1b[31mPRIVATE KEY-----\nkeydata\n-----END PRIVATE KEY-----\npublic\n", redacted + "\npublic\n"},
	} {
		t.Run(tc.label, func(t *testing.T) {
			w := newLogWindow(20)
			if err := w.read(t.Context(), iotest.OneByteReader(strings.NewReader(tc.input))); err != nil {
				t.Fatal(err)
			}
			if got := w.snapshot(); got.Text != tc.want || got.Truncated || !utf8.ValidString(got.Text) {
				t.Fatalf("sanitization returned %q", got.Text)
			}
		})
	}
}

func TestLogFramesAndRing(t *testing.T) {
	prefix := strings.Repeat("x", (32<<10)-2)
	w := newLogWindow(2)
	run := func(raw string) {
		t.Helper()
		if err := w.read(t.Context(), strings.NewReader(raw)); err != nil {
			t.Fatal(err)
		}
	}
	// Include split ANSI and UTF-8 sequences at the internal buffer boundary.
	run(prefix + "\x1b[31m红\x1b[0m\n" + prefix + "界\n")
	if r := w.snapshot(); r.Text != prefix+"\x1b[31m红\x1b[0m\n"+prefix+"界\n" || r.Truncated {
		t.Fatal("corrupt split characters or escape")
	}
	run("third\nfourth\n")
	if r := w.snapshot(); r.Text != "third\nfourth\n" || !r.Truncated {
		t.Fatal("tail did not advance")
	}

	w = newLogWindow(50)
	run("old\n" + strings.Repeat("x", maxLogBytes-1) + "\n")
	if r := w.snapshot(); len(r.Text) != maxLogBytes || !r.Truncated || strings.Contains(r.Text, "old") {
		t.Fatal("too many bytes")
	}
	run(strings.Repeat("x", maxLogBytes+10) + "do-not-display\nnext\n")
	if r := w.snapshot(); r.Text != "[TRUNCATED]\nnext\n" || !r.Truncated {
		t.Fatal("oversized fragment was displayed")
	}
}

func TestLogIncompleteLine(t *testing.T) {
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	r, w := io.Pipe()
	defer r.Close()
	defer w.Close()
	window := newLogWindow(2)
	done := make(chan error, 1)
	go func() { done <- window.read(ctx, r) }()
	if _, err := io.WriteString(w, "one\nto\x1b[3"); err != nil {
		t.Fatal(err)
	}
	if r := window.snapshot(); strings.Contains(r.Text, "to") {
		t.Fatal("partial line published before redaction")
	}
	if _, err := io.WriteString(w, "2mken=hidden\n"); err != nil {
		t.Fatal(err)
	}
	w.Close()
	if err := <-done; err != nil {
		t.Fatal(err)
	}
	if r := window.snapshot(); r.Text != "one\n"+redacted+"\n" {
		t.Fatal("redaction across chunks failed")
	}
}
