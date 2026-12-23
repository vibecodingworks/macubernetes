package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/vibecodingworks/macubernetes/engine/pb"
)

type logReceiver struct {
	pb.Engine_SubscribeServer
	ctx   context.Context
	reply func(textResult)
}

func (r logReceiver) Context() context.Context { return r.ctx }
func (r logReceiver) Send(msg *pb.Response) error {
	var frame textResult
	var fields map[string]any
	if msg.Error != "" || json.Unmarshal([]byte(msg.Payload), &frame) != nil ||
		json.Unmarshal([]byte(msg.Payload), &fields) != nil || fields["stage"] == nil ||
		fields["error"] == nil || fields["text"] == nil || fields["truncated"] == nil {
		return errors.New("invalid log reply")
	}
	r.reply(frame)
	return nil
}

func logQuery(p Profile) readQuery {
	n := 2
	return readQuery{Profile: p, Resource: "pods", Namespace: p.Namespace, Name: "one", UID: "uid", Container: "main", Tail: &n}
}

func writeLogPod(w http.ResponseWriter, uid string) {
	fmt.Fprintf(w, `{"kind":"Pod","metadata":{"name":"one","uid":%q,"namespace":"development"},"spec":{"containers":[{"name":"main"}]}}`, uid)
}

func TestFollowStatusAndIdentity(t *testing.T) {
	for mode, stage := range map[string]string{
		"previous": "config", "scope": "config", "tail": "config", "replaced": "stale",
		"replaced-after": "stale", "denied-after": "rbac", "denied-log": "rbac",
		"forbidden": "rbac", "missing-container": "config", "eof": "api",
	} {
		t.Run(mode, func(t *testing.T) {
			var gets, logs atomic.Int32
			data := "\x1b[32mready\x1b[0m\nto\x1b[31mken=do-not-display"
			s, p, _ := resourceFixture(t, func(w http.ResponseWriter, r *http.Request) {
				if r.Method != "GET" {
					t.Error("unexpected method")
					http.Error(w, "", 400)
					return
				}
				switch r.URL.Path {
				case "/prefix/api/v1/namespaces/development/pods/one":
					n := gets.Add(1)
					if mode == "forbidden" || mode == "denied-after" && n > 1 {
						http.Error(w, "do-not-display", 403)
						return
					}
					if mode == "replaced" || mode == "replaced-after" && n > 1 {
						writeLogPod(w, "new")
						return
					}
					writeLogPod(w, "uid")
				case "/prefix/api/v1/namespaces/development/pods/one/log":
					logs.Add(1)
					q := r.URL.Query()
					if q.Get("follow") != "true" || q.Get("timestamps") != "true" || q.Get("previous") != "false" ||
						q.Get("tailLines") != "2" || q.Get("container") != "main" || q.Has("limitBytes") {
						t.Error("wrong log parameters")
						http.Error(w, "", 400)
						return
					}
					if mode == "denied-log" {
						http.Error(w, "do-not-display", 403)
						return
					}
					io.WriteString(w, data)
				default:
					http.NotFound(w, r)
				}
			})
			q := logQuery(p)
			switch mode {
			case "previous":
				q.Previous = true
			case "scope":
				q.Namespace = "outside"
			case "tail":
				*q.Tail = 0
			case "missing-container":
				q.Container = "unknown"
			}
			ctx, cancel := context.WithTimeout(t.Context(), 4*time.Second)
			defer cancel()
			var out []textResult
			sink := logReceiver{ctx: ctx, reply: func(r textResult) { out = append(out, r) }}
			if err := s.Subscribe(testRequest(t, "followLogs", q), sink); err != nil {
				t.Fatal(err)
			}
			if mode == "eof" {
				if len(out) < 2 || out[len(out)-2] != (textResult{Text: "\x1b[32mready\x1b[0m\n" + redacted}) {
					t.Fatal("missing final sanitized snapshot before EOF")
				}
			} else if len(out) != 1 {
				t.Fatal("unverified log data")
			}
			end := out[len(out)-1]
			if end.ReadDenied != (mode == "forbidden" || mode == "denied-after") {
				t.Fatal("wrong Pod GET denial scope", mode)
			}
			if end.Stage != stage || end.Text != "" || end.Error == "" || strings.Contains(end.Error, "do-not-display") {
				t.Fatal("missing sanitized error", end.Stage)
			}
			switch mode {
			case "previous", "scope", "tail":
				if gets.Load() != 0 {
					t.Fatal("invalid query reached API")
				}
			case "replaced", "forbidden", "missing-container":
				if logs.Load() != 0 {
					t.Fatal("invalid target reached logs")
				}
			default:
				if logs.Load() != 1 {
					t.Fatal("missing or retried stream")
				}
			}
		})
	}
}

func TestFollowSessionCancellation(t *testing.T) {
	for mode, stage := range map[string]string{"cancel": "", "watch": "stale", "generation": "session", "offline": "session"} {
		t.Run(mode, func(t *testing.T) {
			closed := make(chan struct{})
			s, p, offline := resourceFixture(t, func(w http.ResponseWriter, r *http.Request) {
				if !strings.HasSuffix(r.URL.Path, "/log") {
					writeLogPod(w, "uid")
					return
				}
				defer close(closed)
				w.(http.Flusher).Flush()
				<-r.Context().Done()
			})
			ctx, cancel := context.WithTimeout(t.Context(), 3*time.Second)
			defer cancel()
			start := time.Now()
			live := s.currentClient(p)
			n := 0
			err := s.followLogs(ctx, logQuery(p), func(r textResult) bool {
				n++
				if n != 1 || r.Text != "" || r.Error != "" {
					t.Fatal("unexpected initial frame")
				}
				switch mode {
				case "watch":
					s.podChanged(live, Pod{UID: "new", Name: "one", Namespace: p.Namespace}, false)
				case "offline":
					offline()
				case "generation":
					replacement := &activeClient{profile: p, lifetime: t.Context(), client: live.client}
					s.mu.Lock()
					s.active[p.ID] = subscription{generation: 2, live: replacement}
					s.mu.Unlock()
					offline()
				case "cancel":
					cancel()
				}
				return true
			})
			if n != 1 || time.Since(start) > 2*time.Second || stage == "" && err != nil || stage != "" && (err == nil || err.stage != stage) {
				t.Fatal("failure to stop on", mode, err)
			}
			select {
			case <-closed:
			case <-time.After(time.Second):
				t.Fatal("upstream request leaked")
			}
			s.mu.Lock()
			defer s.mu.Unlock()
			if len(s.streams) != 0 {
				t.Fatal("stale stream registration")
			}
		})
	}
}

func TestFollowSlowReaderAndTail(t *testing.T) {
	release := make(chan struct{})
	finished := make(chan struct{})
	s, p, _ := resourceFixture(t, func(w http.ResponseWriter, r *http.Request) {
		if !strings.HasSuffix(r.URL.Path, "/log") {
			writeLogPod(w, "uid")
			return
		}
		io.WriteString(w, "first\n")
		w.(http.Flusher).Flush()
		select {
		case <-r.Context().Done():
			return
		case <-release:
		}
		for i := 0; i < 1000; i++ {
			fmt.Fprintf(w, "event %d\n", i)
		}
		close(finished)
	})
	ctx, cancel := context.WithTimeout(t.Context(), 4*time.Second)
	defer cancel()
	var received []textResult
	var previous time.Time
	err := s.followLogs(ctx, logQuery(p), func(r textResult) bool {
		if len(received) == 0 {
			close(release)
			select {
			case <-finished:
			case <-ctx.Done():
				t.Fatal("no progress during slow send")
			}
		} else if time.Since(previous) < 220*time.Millisecond {
			t.Fatal("stream updates are not coalesced")
		}
		received = append(received, r)
		previous = time.Now()
		return true
	})
	if err == nil || err.stage != "api" || len(received) < 2 || len(received) > 4 ||
		received[len(received)-1] != (textResult{Text: "event 998\nevent 999\n", Truncated: true}) {
		t.Fatal("latest rolling tail missing", len(received), err)
	}
}

func TestLogSnapshotMatchesStreamSanitization(t *testing.T) {
	s, p, _ := resourceFixture(t, func(w http.ResponseWriter, r *http.Request) {
		if !strings.HasSuffix(r.URL.Path, "/log") {
			writeLogPod(w, "uid")
			return
		}
		q := r.URL.Query()
		if q.Get("follow") != "false" || q.Get("timestamps") != "true" || q.Get("limitBytes") != "1048576" {
			t.Error("snapshot parameters changed")
		}
		io.WriteString(w, "\x1b[31mred\x1b[m\x1b[2J\nto\x1b[0mken=do-not-display\n")
	})
	var reply textResult
	readRPC(t, s, "podLogs", logQuery(p), &reply)
	if reply != (textResult{Text: "\x1b[31mred\x1b[m\n" + redacted + "\n"}) {
		t.Fatal("unsafe or uncolored snapshot")
	}
}

func TestFollowIdentityBeforeFirstNonEmptyFrame(t *testing.T) {
	var replaced atomic.Bool
	release := make(chan struct{})
	s, p, _ := resourceFixture(t, func(w http.ResponseWriter, r *http.Request) {
		if !strings.HasSuffix(r.URL.Path, "/log") {
			if replaced.Load() {
				writeLogPod(w, "new")
			} else {
				writeLogPod(w, "uid")
			}
			return
		}
		w.(http.Flusher).Flush()
		select {
		case <-release:
			io.WriteString(w, "must never reach client\n")
			w.(http.Flusher).Flush()
			<-r.Context().Done()
		case <-r.Context().Done():
		}
	})
	ctx, cancel := context.WithTimeout(t.Context(), 3*time.Second)
	defer cancel()
	n := 0
	bad := s.followLogs(ctx, logQuery(p), func(r textResult) bool {
		n++
		if n != 1 || r.Text != "" {
			t.Fatal("leaked replacement output")
		}
		replaced.Store(true)
		close(release)
		return true
	})
	if bad == nil || bad.stage != "stale" || n != 1 {
		t.Fatal("did not detect replacement before first line")
	}
}
