package main

import (
	"context"
	"encoding/base64"
	"encoding/pem"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"sync/atomic"
	"testing"
	"testing/synctest"
	"time"
)

func TestPodListRejectsMixedPages(t *testing.T) {
	const first = `{"kind":"PodList","metadata":{"resourceVersion":"10","continue":"next"},"items":[{"metadata":{"uid":"one","name":"a","namespace":"ns"}}]}`
	for name, second := range map[string]string{
		"version":      `{"kind":"PodList","metadata":{"resourceVersion":"12"},"items":[]}`,
		"duplicateUID": `{"kind":"PodList","metadata":{"resourceVersion":"10"},"items":[{"metadata":{"uid":"one","name":"b","namespace":"ns"}}]}`,
		"replacement":  `{"kind":"PodList","metadata":{"resourceVersion":"10"},"items":[{"metadata":{"uid":"two","name":"a","namespace":"ns"}}]}`,
		"missingUID":   `{"kind":"PodList","metadata":{"resourceVersion":"10"},"items":[{"metadata":{"name":"b","namespace":"ns"}}]}`,
		"tokenLoop":    `{"kind":"PodList","metadata":{"resourceVersion":"10","continue":"next"},"items":[]}`,
	} {
		t.Run(name, func(t *testing.T) {
			var calls atomic.Int32
			api := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if calls.Add(1) == 1 {
					fmt.Fprint(w, first)
				} else {
					fmt.Fprint(w, second)
				}
			}))
			defer api.Close()
			k := &kube{http: api.Client(), endpoint: api.URL}
			rows, rv, bad := k.list(t.Context())
			if rows != nil || rv != "" || bad == nil || bad.fatal || bad.stage != "api" || calls.Load() != 2 {
				t.Fatalf("mixed pages: rows=%d rv=%q error=%v calls=%d", len(rows), rv, bad, calls.Load())
			}
		})
	}
}

func TestWatchRejectsIncompleteFirstChange(t *testing.T) {
	for name, frame := range map[string]string{
		"missingUID":     `{"type":"ADDED","object":{"metadata":{"name":"a","namespace":"ns","resourceVersion":"12"}}}`,
		"missingName":    `{"type":"MODIFIED","object":{"metadata":{"uid":"one","namespace":"ns","resourceVersion":"12"}}}`,
		"missingVersion": `{"type":"DELETED","object":{"metadata":{"uid":"one"}}}`,
		"emptyBookmark":  `{"type":"BOOKMARK","object":{}}`,
	} {
		t.Run(name, func(t *testing.T) {
			feed := podWatchFixture(t, func(w http.ResponseWriter, _ *http.Request) {
				fmt.Fprintln(w, frame)
			})
			timeout := time.After(2 * time.Second)
			for {
				select {
				case e, ok := <-feed:
					if !ok || e.State == "online" || e.State == "blocked" {
						t.Fatalf("invalid first change accepted or permanently blocked: %+v", e)
					}
					if e.State == "retrying" && e.Stage == "watch" {
						return
					}
				case <-timeout:
					t.Fatal("no recovery after malformed change")
				}
			}
		})
	}
}

func TestWatchBacksOffOnRepeatedAPIError(t *testing.T) {
	feed := podWatchFixture(t, func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(200)
		w.(http.Flusher).Flush()
		time.Sleep(180 * time.Millisecond)
		fmt.Fprintln(w, `{"type":"ERROR","object":{"code":429}}`)
	})
	for _, seconds := range []int{1, 2} {
		e := expect(t, feed, "retrying", 3*time.Second)
		if e.Stage != "api" || e.Retry != seconds {
			t.Fatalf("repeated API errors on short watches: got %s retry %d, want %d", e.Stage, e.Retry, seconds)
		}
	}
}

func TestWatchFirstAdditionThenAccessLoss(t *testing.T) {
	revoke := make(chan struct{})
	feed := podWatchFixture(t, func(w http.ResponseWriter, r *http.Request) {
		fmt.Fprintln(w, `{"type":"ADDED","object":{"metadata":{"uid":"one","name":"a","namespace":"ns","resourceVersion":"12"}}}`)
		w.(http.Flusher).Flush()
		select {
		case <-r.Context().Done():
		case <-revoke:
			fmt.Fprintln(w, `{"type":"ERROR","object":{"code":401}}`)
		}
	})
	if e := expect(t, feed, "online", 2*time.Second); e.Pods == nil || len(e.Pods) != 0 {
		t.Fatal("expected the initial empty list")
	}
	if e := expect(t, feed, "online", 2*time.Second); len(e.Pods) != 1 || e.Pods[0].UID != "one" {
		t.Fatal("first Watch event was not applied")
	}
	close(revoke)
	if e := expect(t, feed, "blocked", 2*time.Second); e.Stage != "auth" || e.Pods == nil || len(e.Pods) != 0 {
		t.Fatal("Watch authorization loss did not explicitly clear the cache")
	}
}

type watchEndTransport struct{ err error }

func (tr watchEndTransport) RoundTrip(r *http.Request) (*http.Response, error) {
	body, writer := io.Pipe()
	go func() {
		time.Sleep(60 * time.Second)
		writer.CloseWithError(tr.err)
	}()
	return &http.Response{StatusCode: 200, Body: body, Request: r}, nil
}

func TestWatchLeaseDoesNotMaskTransportError(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		for _, err := range []error{nil, io.ErrUnexpectedEOF} {
			k := &kube{http: &http.Client{Transport: watchEndTransport{err}}, endpoint: "https://watch.invalid/pods"}
			bad := k.watch(context.Background(), "5", make(chan change, 1))
			if (bad == streamExpired) != (err == nil) {
				t.Fatalf("watch completed with %v, got %v", err, bad)
			}
		}
	})
}

// Use a real local TLS connection including the normal profile resolution and
// retry path. A healthy watch is allowed to be completely idle.
func podWatchFixture(t *testing.T, watch http.HandlerFunc) <-chan Event {
	t.Helper()
	api := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.URL.Path == "/version":
			fmt.Fprint(w, `{"gitVersion":"test"}`)
		case r.URL.Query().Get("watch") == "true":
			watch(w, r)
		default:
			fmt.Fprint(w, `{"kind":"PodList","metadata":{"resourceVersion":"11"},"items":[]}`)
		}
	}))
	t.Cleanup(api.Close)
	ca := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: api.Certificate().Raw})
	cfg := fmt.Sprintf(`apiVersion: v1
kind: Config
current-context: test
clusters:
- name: k
  cluster: {server: %s, certificate-authority-data: %s}
contexts:
- name: test
  context: {cluster: k}
`, api.URL, base64.StdEncoding.EncodeToString(ca))
	feed, _ := events(t, Profile{File: "managed://test", ConfigText: cfg})
	return feed
}

func TestWatchShortStreamsAndIdleRecovery(t *testing.T) {
	var calls atomic.Int32
	feed := podWatchFixture(t, func(w http.ResponseWriter, r *http.Request) {
		switch calls.Add(1) {
		case 1:
			// A 410 inside an HTTP 200 response is still a failed watch.
			fmt.Fprintln(w, `{"type":"ERROR","object":{"code":410}}`)
		case 2:
			w.WriteHeader(200)
		case 3:
			w.WriteHeader(200)
			w.(http.Flusher).Flush()
			time.Sleep(300 * time.Millisecond)
		default:
			w.WriteHeader(200)
			w.(http.Flusher).Flush()
			<-r.Context().Done()
		}
	})
	timeout := time.After(8 * time.Second)
	retries := 0
	for {
		select {
		case <-timeout:
			t.Fatal("idle watch did not recover")
		case e, ok := <-feed:
			if !ok || e.State == "blocked" {
				t.Fatalf("unexpected stop: %+v", e)
			}
			switch e.State {
			case "online":
				if retries == 0 {
					t.Error("published a snapshot for an immediate 410 or empty EOF")
				}
				if retries == 2 {
					if e.Pods == nil || calls.Load() != 4 {
						t.Fatalf("wrong recovery snapshot: %+v, calls=%d", e, calls.Load())
					}
					return
				}
			case "retrying":
				retries++
				if retries > 2 || e.Retry != retries || e.Stage != "watch" || e.Pods != nil {
					t.Fatalf("short watch reset retry delay or cleared snapshot: %+v", e)
				}
			}
		}
	}
}
