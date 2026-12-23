package main

import (
	"context"
	"encoding/json"
	"io"
	"maps"
	"os"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/vibecodingworks/macubernetes/engine/pb"
)

type following struct {
	pb.Engine_SubscribeClient
	cancel context.CancelFunc
}

func (c engineClient) follow(t *testing.T, q obj) following {
	t.Helper()
	ctx, cancel := context.WithTimeout(t.Context(), 20*time.Second)
	t.Cleanup(cancel)
	raw, err := json.Marshal(q)
	if err != nil {
		t.Fatal(err)
	}
	s, err := c.Subscribe(ctx, &pb.Request{Command: "followLogs", Token: c.token, Payload: string(raw)})
	if err != nil {
		t.Fatal("subscribe followLogs", err)
	}
	return following{s, cancel}
}

func (s following) next(t *testing.T) readReply {
	t.Helper()
	msg, err := s.Recv()
	if err != nil {
		t.Fatal("unexpected log stream termination", err)
	}
	var out readReply
	if msg.Error != "" || json.Unmarshal([]byte(msg.Payload), &out) != nil {
		t.Fatal("invalid log message")
	}
	if strings.Contains(out.Text, "synthetic-log-canary") {
		t.Fatal("unmasked synthetic log marker")
	}
	return out
}

// Error replies are terminal. The engine must neither silently resume a
// failed stream nor include old Pod bytes in an error message.
func (s following) stopped(t *testing.T, allowInFlight bool, stages ...string) readReply {
	t.Helper()
	for {
		out := s.next(t)
		if out.Stage == "" && allowInFlight {
			continue
		}
		if !slices.Contains(stages, out.Stage) || out.Text != "" || out.Error == "" {
			t.Fatalf("expected empty terminal error %v, got %q", stages, out.Stage)
		}
		if _, err := s.Recv(); err != io.EOF {
			t.Fatal("followLogs did not end on error", err)
		}
		return out
	}
}

func (s following) until(t *testing.T, text string) readReply {
	t.Helper()
	for {
		r := s.next(t)
		if r.Stage != "" || r.Error != "" {
			t.Fatal("failed to follow", r.Stage)
		}
		if strings.Contains(r.Text, text) {
			return r
		}
	}
}

func followSetup(t *testing.T) (*lab, engineClient, obj, obj, events) {
	t.Helper()
	bin := os.Getenv("KH_ENGINE")
	if bin == "" {
		t.Skip("set KH_ENGINE to verify Follow over a private Unix socket")
	}
	l, err := setup(t.TempDir(), 20, io.Discard)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(l.close)
	c := startEngine(t, bin, l)
	ctx, cancel := context.WithCancel(t.Context())
	t.Cleanup(cancel)
	open := func(profile obj) (obj, events) {
		t.Helper()
		channel := c.subscribe(t, ctx, profile)
		ready := channel.wait(t, "online", 8*time.Second)
		for _, row := range ready.Pods {
			if strings.HasPrefix(row.Name, "api-gateway-") {
				q := objectRequest(profile, "pods", row.Namespace, row.Name, row.UID)
				q["container"] = "api-gateway"
				return q, channel
			}
		}
		t.Fatal("no lab gateway")
		return nil, nil
	}
	ssh, watch := open(l.tunnelProfile("follow-ssh"))
	direct, _ := open(obj{"id": "follow-direct", "file": l.files.Kubeconfig, "context": "direct-lab"})
	return l, c, ssh, direct, watch
}

func TestEngineFollowSnapshots(t *testing.T) {
	l, c, ssh, direct, _ := followSetup(t)
	// Snapshot and follow modes should accept the same safe SGR forms.
	for _, q := range []obj{ssh, direct} {
		reply := c.read(t, "podLogs", q, "")
		checkLogStyles(t, reply.Text)
	}
	direct["container"], direct["tail"] = "proxy", 3
	a, b := c.follow(t, ssh), c.follow(t, direct)
	first := a.until(t, "GET /readyz")
	checkLogStyles(t, first.Text)
	b.until(t, "/proxy current")
	l.waitLogFollowers(t, 2)
	second := a.until(t, "GET /healthz")
	if !strings.HasPrefix(second.Text, first.Text) || !strings.Contains(second.Text[len(first.Text):], "\x1b[") {
		t.Fatal("expected complete colored snapshot after tick")
	}
	a.until(t, "GET /v1/products/")
	a.until(t, "Cache hit  key=product:")
	roll := b.until(t, "Reused upstream connection")
	if strings.Count(strings.TrimSuffix(roll.Text, "\n"), "\n") != 2 || strings.Contains(roll.Text, "/proxy current") {
		t.Fatal("tail window did not roll forward")
	}
	a.cancel()
	l.waitLogFollowers(t, 1)
	if c.call(t, "ping", nil, time.Second) != "pong" {
		t.Fatal("engine stalled during cancellation")
	}
	next := b.next(t)
	if next.Stage != "" || next.Text == roll.Text {
		t.Fatal("independent follower did not continue")
	}
	b.cancel()
	l.waitLogFollowers(t, 0)
	t.Log("dual snapshots, ANSI passthrough, bounded tail, independent streaming and cancellation passed")
}

func checkLogStyles(t *testing.T, text string) {
	t.Helper()
	for _, part := range []string{"\x1b[32m", "\x1b[38;5;", "\x1b[38;2;", "\x1b[0m", "[REDACTED]"} {
		if !strings.Contains(text, part) {
			t.Fatal("missing SGR or redaction marker in engine response")
		}
	}
	if strings.Contains(text, "synthetic-log-canary") {
		t.Fatal("synthetic marker not masked")
	}
}

func TestEngineFollowIdentity(t *testing.T) {
	l, c, ssh, _, watch := followSetup(t)
	for field, v := range (obj{"previous": true, "tail": 0, "container": "missing", "uid": "old-pod"}) {
		bad := maps.Clone(ssh)
		bad[field] = v
		stage := "config"
		if field == "uid" {
			stage = "stale"
		}
		c.follow(t, bad).stopped(t, false, stage)
	}
	l.setMode(t, "logs-forbidden")
	if c.follow(t, ssh).stopped(t, false, "rbac").ResumeOnReconnect {
		t.Fatal("RBAC denial invited an automatic retry")
	}
	l.setMode(t, "replaced-during-log")
	c.follow(t, ssh).stopped(t, false, "stale")
	l.setMode(t, "normal")
	l.waitLogFollowers(t, 0)
	for _, tc := range []struct{ mode, stage string }{{"logs-eof", "api"}, {"replaced-before-stream", "stale"}} {
		s := c.follow(t, ssh)
		s.until(t, "GET /readyz")
		l.setMode(t, tc.mode)
		s.stopped(t, true, tc.stage)
		l.waitLogFollowers(t, 0)
		l.setMode(t, "normal")
	}
	// Hold the HTTP log stream open. A Pod DELETED event must terminate it
	// without waiting for the periodic four-second object revalidation.
	s := c.follow(t, ssh)
	s.until(t, "GET /readyz")
	start := time.Now()
	l.setMode(t, "logs-deleted")
	s.stopped(t, true, "stale")
	if time.Since(start) >= 3*time.Second {
		t.Fatal("Pod watch did not promptly cancel a deleted Pod's logs")
	}
	l.waitLogFollowers(t, 0)
	for {
		snapshot := watch.wait(t, "online", 3*time.Second)
		if len(snapshot.Pods) == 19 {
			break
		}
	}
	l.setMode(t, "normal")
	t.Log("follow rejected invalid options, RBAC, UID changes, unexpected EOF and a live Pod deletion")
}

func TestEngineFollowRetryableLogFailure(t *testing.T) {
	l, c, ssh, direct, _ := followSetup(t)
	a, b := c.follow(t, ssh), c.follow(t, direct)
	a.until(t, "GET /readyz")
	b.until(t, "GET /readyz")
	l.setMode(t, "logs-transient")
	if !a.stopped(t, true, "api").ResumeOnReconnect {
		t.Fatal("active log I/O failure was reported as permanent")
	}
	if !c.follow(t, ssh).stopped(t, false, "api").ResumeOnReconnect {
		t.Fatal("HTTP 503 cannot be retried on the same watch")
	}
	b.until(t, "GET /healthz")
	l.setMode(t, "normal")
	restored := c.follow(t, ssh)
	restored.until(t, "GET /healthz")
	restored.cancel()
	b.cancel()
	l.waitLogFollowers(t, 0)
	t.Log("log-only outage is retryable without reconnecting the Pod watch, and Beta logs stay live")
}

func TestEngineFollowOutage(t *testing.T) {
	l, c, ssh, direct, watch := followSetup(t)
	a, b := c.follow(t, ssh), c.follow(t, direct)
	a.until(t, "GET /readyz")
	b.until(t, "GET /readyz")
	l.setMode(t, "ssh-down")
	a.stopped(t, true, "api", "session", "ssh")
	watch.wait(t, "retrying", 9*time.Second)
	l.waitLogFollowers(t, 1)
	b.until(t, "GET /healthz")
	l.setMode(t, "normal")
	watch.wait(t, "online", 12*time.Second)
	l.waitLogFollowers(t, 1)
	fresh := c.follow(t, ssh)
	fresh.until(t, "GET /healthz")
	l.waitLogFollowers(t, 2)
	fresh.cancel()
	b.cancel()
	l.waitLogFollowers(t, 0)
	t.Log("SSH failure stopped its stream, direct remained online and explicit re-open succeeded")
}

func TestStalledFollowersReleaseCapacity(t *testing.T) {
	l, c, ssh, direct, watch := followSetup(t)
	l.setMode(t, "large-log")
	// All sixteen readers stay connected without ever calling Recv. Keep
	// the ordinary active limit, then stall the second full rolling frame.
	for range 16 {
		c.follow(t, ssh)
	}
	l.waitLogFollowers(t, 16)
	c.follow(t, direct).stopped(t, false, "session")
	time.Sleep(logInterval + 500*time.Millisecond)
	l.setMode(t, "forbidden")
	watch.wait(t, "blocked", 6*time.Second)
	l.waitSessions(t, 0)
	l.waitLogFollowers(t, 0)

	// The old gRPC handlers can still be waiting for their clients. Beta
	// must be able to open a log, terminal and forward concurrently.
	b := c.follow(t, direct)
	b.until(t, "GET /readyz")
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	gateway := pod{UID: direct["uid"].(string), Name: direct["name"].(string), Namespace: direct["namespace"].(string)}
	c.openDemo(t, ctx, direct["profile"].(obj), []pod{gateway})
	b.cancel()
	l.waitLogFollowers(t, 0)
}
