package main

import (
	"context"
	"testing"
	"testing/synctest"
	"time"

	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
)

func TestStalledTerminalDelivery(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		ctx, cancel := context.WithCancelCause(t.Context())
		defer cancel(nil)
		profile := Profile{ID: "alpha"}
		live := &activeClient{profile: profile, lifetime: t.Context()}
		s := &server{active: map[string]subscription{profile.ID: {live: live}}}
		p := &podStream{ctx: ctx, cancel: cancel, terminal: true, live: live, input: make(chan string, 1)}
		p.ready.Store(true)
		if bad := s.register("tty", p); bad != nil {
			t.Fatal(bad)
		}
		send := boundedPodSend(p, func(streamEvent) bool {
			time.Sleep(4 * time.Second)
			return true
		})
		if send(streamEvent{State: "output"}) {
			t.Fatal("terminal kept sending after a stalled write")
		}
		if bad, ok := context.Cause(ctx).(*problem); !ok || bad.stage != "session" || live.lifetime.Err() != nil {
			t.Fatal("terminal delivery timeout did not stay local to the stream")
		}
		if reply := s.control("terminalInput", streamControl{StreamID: "tty", Text: "pwd"}); reply.State != "error" || len(p.input) != 0 {
			t.Fatal("stale terminal accepted input")
		}
	})
}

func TestBlockedFinalStatusesHaveBoundedRPCs(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		s := &server{token: "test"}
		req := testRequest(t, "followLogs", logQuery(Profile{ID: "offline"}))
		release := make(chan struct{})
		stalled := logReceiver{ctx: t.Context(), reply: func(textResult) { <-release }}
		results := make(chan error, 2*maxPodStreams)
		for range cap(results) {
			go func() { results <- s.Subscribe(req, stalled) }()
		}
		synctest.Wait()
		if len(results) != 0 {
			t.Error("an RPC returned while its last Send was blocked")
		}
		next := logReceiver{ctx: t.Context(), reply: func(textResult) {}}
		if status.Code(s.Subscribe(req, next)) != codes.ResourceExhausted {
			t.Error("another stalled RPC could exceed the global limit")
		}
		close(release)
		for range cap(results) {
			if err := <-results; err != nil {
				t.Fatal(err)
			}
		}
		if err := s.Subscribe(req, next); err != nil {
			t.Fatal("RPC capacity did not recover", err)
		}
	})
}
