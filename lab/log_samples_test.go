package main

import (
	"bufio"
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"regexp"
	"strings"
	"testing"
	"time"
)

func TestLogColorHistory(t *testing.T) {
	l, err := setup(t.TempDir(), 20, io.Discard)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(l.close)
	read := func(query string) []string {
		t.Helper()
		req := httptest.NewRequest("GET", "/log?"+query, nil)
		w := httptest.NewRecorder()
		l.podLog("direct", l.pod("direct", 0, l.rev()), w, req, func(code int, _ string) { t.Fatal("unexpected log status", code) })
		return strings.Split(strings.TrimSuffix(w.Body.String(), "\n"), "\n")
	}
	records := read("container=api-gateway&tailLines=200&timestamps=true")
	if len(records) < 25 || len(records) > 35 {
		t.Fatal("unrepresentative service log length")
	}
	var last time.Time
	var structured, continuations int
	seen := map[string]bool{}
	stripSGR := regexp.MustCompile("\\x1b\\[[0-9;]+m")
	for _, record := range records {
		stamp, line, ok := strings.Cut(record, " ")
		now, err := time.Parse(time.RFC3339Nano, stamp)
		if !ok || err != nil || !now.After(last) {
			t.Fatal("invalid Kubernetes log timestamp")
		}
		last = now
		plain := stripSGR.ReplaceAllString(line, "")
		if strings.Contains(plain, "\x1b") || (line != plain && !strings.Contains(line, "\x1b[0m")) {
			t.Fatal("unexpected or unterminated control sequence")
		}
		if strings.HasPrefix(plain, "{") {
			if !json.Valid([]byte(plain)) {
				t.Fatal("invalid structured sample")
			}
			structured++
		}
		if strings.HasPrefix(plain, "      ") {
			continuations++
		}
		seen[plain] = true
	}
	if len(seen) != len(records) || structured < 2 || continuations < 2 {
		t.Fatal("expected distinct records, JSON events and a multiline trace")
	}
	full := strings.Join(records, "\n")
	for _, part := range []string{"INFO", "DEBUG", "WARN", "ERROR", "\x1b[38;5;", "\x1b[38;2;", "GET /readyz", "/api-gateway current"} {
		if !strings.Contains(full, part) {
			t.Fatal("missing service-log feature")
		}
	}
	short := read("container=proxy&previous=true&tailLines=2")
	if len(short) != 2 || !strings.Contains(short[0], "/proxy previous") || !strings.Contains(short[1], "shutdown complete") {
		t.Fatal("incorrect previous container selection")
	}
	if strings.Contains(short[0], last.Format("2006-01-02")) {
		t.Fatal("timestamps appeared without a request")
	}
}

func (l *lab) waitLogFollowers(t *testing.T, want int32) {
	t.Helper()
	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		if l.logFollowers.Load() == want {
			return
		}
		time.Sleep(20 * time.Millisecond)
	}
	t.Fatalf("expected %d active log handlers, observed %d", want, l.logFollowers.Load())
}

func TestLogFollowHTTP(t *testing.T) {
	l, err := setup(t.TempDir(), 20, io.Discard)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(l.close)
	ctx, cancel := context.WithTimeout(t.Context(), 8*time.Second)
	defer cancel()
	// Only use a loopback HTTP listener and a synthetic Pod.
	stream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		l.podLog("direct", l.pod("direct", 0, l.rev()), w, r, func(code int, _ string) { w.WriteHeader(code) })
	}))
	defer stream.Close()
	req, _ := http.NewRequestWithContext(ctx, "GET", stream.URL+"/log?follow=true&timestamps=true&tailLines=1", nil)
	resp, err := stream.Client().Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	reader := bufio.NewScanner(resp.Body)
	var previous time.Time
	for i, want := range []string{"GET /readyz", "GET /healthz", "GET /v1/products/", "Cache hit"} {
		if !reader.Scan() || !strings.Contains(reader.Text(), want) || !strings.Contains(reader.Text(), "\x1b[") {
			t.Fatal("missing colored log record", i)
		}
		stamp, _, _ := strings.Cut(reader.Text(), " ")
		current, err := time.Parse(time.RFC3339Nano, stamp)
		if err != nil || !current.After(previous) {
			t.Fatal("nonmonotonic live stream")
		}
		if i > 1 && (current.Sub(previous) < time.Second || current.Sub(previous) > 2*time.Second) {
			t.Fatal("unexpected stream cadence")
		}
		previous = current
	}
	l.waitLogFollowers(t, 1)
	cancel()
	l.waitLogFollowers(t, 0)
}
