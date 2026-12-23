package main

import (
	"context"
	"encoding/json"
	"io"
	"os"
	"testing"
	"time"

	"github.com/vibecodingworks/macubernetes/engine/pb"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
)

func TestLateSubscriptionKeepsSSHStreams(t *testing.T) {
	path := os.Getenv("KH_ENGINE")
	if path == "" {
		t.Skip("set KH_ENGINE to test retry ordering over gRPC and SSH")
	}
	l, err := setup(t.TempDir(), 20, io.Discard)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(l.close)
	c := startEngine(t, path, l)
	ctx, cancel := context.WithTimeout(t.Context(), 15*time.Second)
	defer cancel()
	p := l.tunnelProfile("alpha")
	p["subscriptionSequence"] = 3
	current := c.subscribe(t, ctx, p)
	rows := current.wait(t, "online", 5*time.Second).Pods
	delete(p, "subscriptionSequence") // The order must never become part of the borrowed profile.
	demo := c.openDemo(t, ctx, p, rows)

	// Deliver an older retry and a duplicate after the user opened streams.
	// Keep the callers alive to simulate a cancellation still in transit.
	p["namespace"] = "platform"
	for _, seq := range []int{2, 1, 3} {
		p["subscriptionSequence"] = seq
		e := <-c.subscribe(t, ctx, p)
		if status.Code(e.err) != codes.Canceled || e.State != "" {
			t.Fatalf("late subscription %d: state=%q error=%v", seq, e.State, e.err)
		}
		demo.exercise(t)
	}
	l.waitSessions(t, 1)
	p["subscriptionSequence"] = 4
	replacement := c.subscribe(t, ctx, p)
	if len(replacement.wait(t, "online", 5*time.Second).Pods) != 8 {
		t.Fatal("newer subscription failed to replace the original")
	}
	demo.disconnected(t)
	cancel()
	l.waitSessions(t, 0)
}

func TestReplaceStalledSnapshotReader(t *testing.T) {
	testStalledSnapshotReader(t, false)
}

func TestRevokeStalledSnapshotReader(t *testing.T) {
	testStalledSnapshotReader(t, true)
}

func testStalledSnapshotReader(t *testing.T, revoke bool) {
	t.Helper()
	path := os.Getenv("KH_ENGINE")
	if path == "" {
		t.Skip("set KH_ENGINE to test stalled delivery over gRPC and SSH")
	}
	l, err := setup(t.TempDir(), 10000, io.Discard)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(l.close)
	c := startEngine(t, path, l)
	ctx, cancel := context.WithTimeout(t.Context(), 20*time.Second)
	defer cancel()
	p := l.tunnelProfile("alpha")
	p["subscriptionSequence"] = 1
	body, err := json.Marshal(p)
	if err != nil {
		t.Fatal(err)
	}
	// Deliberately never call Recv. A second full snapshot cannot clear the
	// stream's flow-control window while the first is unread.
	unread, err := c.Subscribe(ctx, &pb.Request{Token: c.token, Command: "subscribe", Payload: string(body)})
	if err != nil {
		t.Fatal(err)
	}
	l.waitSessions(t, 1)
	deadline := time.Now().Add(6 * time.Second)
	for {
		var reply struct{ Stage string }
		if err := json.Unmarshal([]byte(c.call(t, "nodes", p, 2*time.Second)), &reply); err != nil {
			t.Fatal(err)
		}
		if reply.Stage == "" {
			break
		}
		if reply.Stage != "session" || time.Now().After(deadline) {
			t.Fatal("original subscription never became active", reply.Stage)
		}
		time.Sleep(50 * time.Millisecond)
	}
	l.setMode(t, "logs-deleted")
	time.Sleep(time.Second) // 500 ms Lab watch tick plus the engine's coalescing interval.
	if revoke {
		// The RPC is still open, but the client stopped reading its snapshots.
		// Do not rely on a retry or caller cancellation to retire the session.
		l.setMode(t, "forbidden")
	}
	beta := obj{"id": "beta", "file": l.files.Kubeconfig, "context": "direct-lab", "subscriptionSequence": 2}
	if len(c.subscribe(t, ctx, beta).wait(t, "online", 6*time.Second).Pods) != 10000 {
		t.Fatal("stalled reader disrupted the other cluster")
	}
	if revoke {
		l.waitSessions(t, 0)
		// Lab still permits nodes. Only session invalidation can deny the
		// request, including while gRPC Send is awaiting window credit.
		for _, tc := range []struct {
			profile obj
			stage   string
		}{{p, "session"}, {beta, ""}} {
			var reply struct{ Stage string }
			if err := json.Unmarshal([]byte(c.call(t, "nodes", tc.profile, 2*time.Second)), &reply); err != nil || reply.Stage != tc.stage {
				t.Fatalf("unexpected %s session after stalled delivery: stage=%q, err=%v", tc.profile["id"], reply.Stage, err)
			}
		}
		if ctx.Err() != nil {
			t.Fatal("caller canceled the original stream before the worker retired")
		}
		return
	}
	p["subscriptionSequence"] = 3
	p["namespace"] = "sandbox"
	replacement := c.subscribe(t, ctx, p)
	if len(replacement.wait(t, "online", 6*time.Second).Pods) != 0 {
		t.Fatal("replacement did not use the requested namespace")
	}
	l.waitSessions(t, 1)
	if unread.Context().Err() != nil {
		t.Fatal("caller canceled the original stream before the replacement")
	}
	cancel()
	l.waitSessions(t, 0)
}
