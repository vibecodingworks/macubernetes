package main

import (
	"context"
	"encoding/json"
	"errors"
	"testing"
	"testing/synctest"
	"time"

	"github.com/vibecodingworks/macubernetes/engine/pb"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
)

type subscriptionProbe struct {
	pb.Engine_SubscribeServer
	ctx    context.Context
	sent   int
	last   Event
	onSend func()
}

func (p *subscriptionProbe) Context() context.Context { return p.ctx }
func (p *subscriptionProbe) Send(reply *pb.Response) error {
	p.sent++
	if p.onSend != nil {
		p.onSend()
	}
	return json.Unmarshal([]byte(reply.Payload), &p.last)
}

func TestCanceledSubscriptionPreservesLiveClient(t *testing.T) {
	p := Profile{ID: "alpha", File: "managed://fixture"}
	lifetime, stop := context.WithCancel(t.Context())
	defer stop()
	live := &activeClient{profile: p, lifetime: lifetime}
	s := &server{token: "test", active: map[string]subscription{
		p.ID: {generation: 1, sequence: 10, live: live, cancel: stop, done: make(chan struct{})},
	}}
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	probe := &subscriptionProbe{ctx: ctx}
	err := s.Subscribe(testRequest(t, "subscribe", p), probe)
	if !errors.Is(err, context.Canceled) || s.currentClient(p) != live || probe.sent != 0 {
		t.Fatal("canceled retry displaced a healthy client")
	}
	// No cancellation has reached the server for these streams. Neither
	// an older request nor a duplicate is allowed to cancel the current one.
	for _, seq := range []uint64{9, 10} {
		probe := &subscriptionProbe{ctx: t.Context()}
		body := map[string]any{"id": p.ID, "file": p.File, "subscriptionSequence": seq}
		err := s.Subscribe(testRequest(t, "subscribe", body), probe)
		if status.Code(err) != codes.Canceled || s.currentClient(p) != live || probe.sent != 0 {
			t.Fatalf("request %d displaced a healthy client", seq)
		}
	}
}

func TestSubscriptionRequestOrder(t *testing.T) {
	s := &server{token: "test", active: make(map[string]subscription)}
	// No config contents: an accepted request emits connecting and blocked,
	// then exits without touching disk, credentials or a network endpoint.
	try := func(id string, order uint64, accept bool) {
		t.Helper()
		body := map[string]any{"id": id, "file": "managed://fixture"}
		if order > 0 {
			body["subscriptionSequence"] = order
		}
		probe := &subscriptionProbe{ctx: t.Context()}
		err := s.Subscribe(testRequest(t, "subscribe", body), probe)
		if accept {
			if err != nil || probe.sent != 2 || probe.last.State != "blocked" {
				t.Fatalf("expected %s/%d to start, sent=%d error=%v", id, order, probe.sent, err)
			}
		} else if status.Code(err) != codes.Canceled || probe.sent != 0 {
			t.Fatalf("late subscription %s/%d reached profile resolution", id, order)
		}
	}
	try("alpha", 8, true)
	try("alpha", 6, false)
	try("alpha", 8, false)
	try("beta", 7, true)
	try("alpha", 9, true)
	try("legacy", 0, true)
	try("legacy", 0, true)
}

func TestSubscriptionReplacementDuringStalledSend(t *testing.T) {
	s := &server{token: "test", active: make(map[string]subscription)}
	request := func(seq int) *pb.Request {
		return testRequest(t, "subscribe", map[string]any{"id": "alpha", "file": "managed://fixture", "subscriptionSequence": seq})
	}
	blocked, release := make(chan struct{}), make(chan struct{})
	old := &subscriptionProbe{ctx: t.Context(), onSend: func() {
		close(blocked)
		<-release
	}}
	finished := make(chan struct{})
	first := request(1)
	go func() {
		defer close(finished)
		_ = s.Subscribe(first, old)
	}()
	defer func() {
		close(release)
		<-finished
	}()
	select {
	case <-blocked:
	case <-time.After(time.Second):
		t.Fatal("first subscription did not reach Send")
	}
	s.mu.Lock()
	cleaned := s.active["alpha"].done
	s.mu.Unlock()
	next := &subscriptionProbe{ctx: t.Context(), onSend: func() {
		select {
		case <-cleaned:
		default:
			t.Error("new subscription started before the old worker exited")
		}
	}}
	if err := s.Subscribe(request(2), next); err != nil || next.sent != 2 || next.last.State != "blocked" {
		t.Fatalf("replacement waiting on previous Send or lost terminal state: %v", err)
	}
}

func TestSubscriptionStalledSendRetiresWorkerOnly(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		s := &server{token: "test", active: make(map[string]subscription)}
		req := testRequest(t, "subscribe", map[string]any{"id": "alpha", "file": "managed://fixture", "subscriptionSequence": 1})
		release := make(chan struct{})
		probe := &subscriptionProbe{ctx: t.Context(), onSend: func() { <-release }}
		result := make(chan error, 1)
		go func() { result <- s.Subscribe(req, probe) }()
		synctest.Wait()
		s.mu.Lock()
		done := s.active["alpha"].done
		s.mu.Unlock()
		if probe.sent != 1 || done == nil {
			close(release)
			t.Fatal("subscription never reached Send")
		}
		time.Sleep(4 * time.Second)
		synctest.Wait()
		s.mu.Lock()
		_, active := s.active["alpha"]
		stale := s.staleSubscription("alpha", 1)
		s.mu.Unlock()
		if active || !stale {
			t.Error("stalled subscription kept its worker or forgot its sequence")
		}
		select {
		case <-result:
			close(release)
			t.Fatal("RPC handler returned while Send was still using the stream")
		default:
		}
		close(release)
		if err := <-result; !errors.Is(err, context.Canceled) || probe.sent != 1 {
			t.Fatalf("unexpected completion after Send resumed: err=%v events=%d", err, probe.sent)
		}
	})
}
