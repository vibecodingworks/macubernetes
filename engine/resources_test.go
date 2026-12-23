package main

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"reflect"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/vibecodingworks/macubernetes/engine/pb"
)

func resourceFixture(t *testing.T, handler http.HandlerFunc) (*server, Profile, context.CancelFunc) {
	t.Helper()
	api := httptest.NewTLSServer(handler)
	t.Cleanup(api.Close)
	profile := Profile{ID: "selected", Context: "private", File: "unopened", Namespace: "development", SSH: true, Host: "example.invalid"}
	lifetime, closeSession := context.WithCancel(t.Context())
	t.Cleanup(closeSession)
	client := &kube{http: api.Client(), base: api.URL + "/prefix", endpoint: api.URL + "/prefix/api/v1/namespaces/development/pods"}
	active := &activeClient{profile: profile, lifetime: lifetime, client: client}
	return &server{token: "test", active: map[string]subscription{profile.ID: {generation: 1, live: active}}}, profile, closeSession
}

func callResources(t *testing.T, s *server, p Profile, name string) resourceResult {
	t.Helper()
	req, _ := json.Marshal(p)
	res, err := s.Call(t.Context(), &pb.Request{Token: "test", Command: name, Payload: string(req)})
	if err != nil || res.Error != "" {
		t.Fatalf("RPC %v: %v", res, err)
	}
	var reply resourceResult
	if json.Unmarshal([]byte(res.Payload), &reply) != nil || reply.Items == nil {
		t.Fatalf("unexpected response %s", res.Payload)
	}
	// Required fields, including empty strings, must also decode in Swift.
	var wire map[string]json.RawMessage
	json.Unmarshal([]byte(res.Payload), &wire)
	if wire["stage"] == nil || wire["error"] == nil {
		t.Fatal("missing stage/error")
	}
	var rows []map[string]json.RawMessage
	json.Unmarshal(wire["items"], &rows)
	for _, row := range rows {
		for _, key := range []string{"name", "status", "ip", "version", "roles", "os", "created"} {
			if row[key] == nil {
				t.Fatalf("missing %s in %s", key, res.Payload)
			}
		}
	}
	return reply
}

func TestResourcePagesAndFields(t *testing.T) {
	s, p, _ := resourceFixture(t, func(w http.ResponseWriter, r *http.Request) {
		q := r.URL.Query()
		if r.Method != "GET" || q.Get("limit") == "" || q.Get("watch") != "" {
			http.Error(w, "invalid request", 400)
			return
		}
		switch r.URL.Path {
		case "/prefix/api/v1/nodes":
			switch q.Get("continue") {
			case "":
				fmt.Fprint(w, `{"kind":"NodeList","metadata":{"resourceVersion":"8","continue":"a +&="},"items":[
     {"metadata":{"name":"z","labels":{"node-role.kubernetes.io/worker":"","node-role.kubernetes.io/control-plane":"","kubernetes.io/role":"worker","other":"hidden"},"creationTimestamp":"1970-01-01T00:00:01Z"},
      "spec":{"unschedulable":true},"status":{"conditions":[{"type":"Other","status":"False"},{"type":"Ready","status":"True"}],
      "addresses":[{"type":"ExternalIP","address":"external"},{"type":"InternalIP","address":"internal"}],"nodeInfo":{"osImage":"Fixture OS","kubeletVersion":"v1.33"}}}]}`)
			case "a +&=":
				fmt.Fprint(w, `{"kind":"NodeList","metadata":{"resourceVersion":"8"},"items":[
    {"metadata":{"name":"a"},"status":{"conditions":[{"type":"Ready","status":"False"}],"addresses":[{"type":"ExternalIP","address":"secondary"}],"nodeInfo":{"operatingSystem":"linux"}}},
    {"metadata":{"name":"b"}}]}`)
			default:
				http.Error(w, "lost continuation token", 400)
			}
		case "/prefix/api/v1/namespaces":
			if q.Get("continue") == "" {
				fmt.Fprint(w, `{"kind":"NamespaceList","metadata":{"resourceVersion":"10","continue":"next"},"items":[{"metadata":{"name":"empty"},"status":{"phase":"Active"}}]}`)
			} else {
				fmt.Fprint(w, `{"kind":"NamespaceList","metadata":{"resourceVersion":"10"},"items":[{"metadata":{"name":"gone","deletionTimestamp":"2026-01-01T00:00:00Z"}}]}`)
			}
		default:
			http.NotFound(w, r)
		}
	})
	nodes := callResources(t, s, p, "nodes")
	want := []resourceItem{
		{Name: "a", Status: "NotReady", IP: "secondary", OS: "linux"},
		{Name: "b", Status: "Unknown"},
		{Name: "z", Status: "Ready, SchedulingDisabled", IP: "internal", OS: "Fixture OS", Version: "v1.33", Roles: "control-plane, worker", Created: 1},
	}
	if nodes.Error != "" || nodes.Stage != "" || !reflect.DeepEqual(nodes.Items, want) {
		t.Fatalf("unexpected nodes: %+v", nodes)
	}
	ns := callResources(t, s, p, "namespaces")
	if ns.Error != "" || !reflect.DeepEqual(ns.Items, []resourceItem{{Name: "empty", Status: "Active"}, {Name: "gone", Status: "Terminating"}}) {
		t.Fatalf("unexpected namespaces: %+v", ns)
	}
}

func TestResourceDenialAndStaleProfiles(t *testing.T) {
	var count atomic.Int32
	s, p, closeSession := resourceFixture(t, func(w http.ResponseWriter, r *http.Request) {
		count.Add(1)
		if strings.HasSuffix(r.URL.Path, "/nodes") && r.URL.Query().Get("continue") == "" {
			fmt.Fprint(w, `{"kind":"NodeList","metadata":{"continue":"next"},"items":[{"metadata":{"name":"must-not-leak"}}]}`)
			return
		}
		http.Error(w, "sensitive server output", 403)
	})
	for _, name := range []string{"nodes", "namespaces"} {
		result := callResources(t, s, p, name)
		if result.Stage != "rbac" || !strings.Contains(result.Error, "list "+name) || strings.Contains(result.Error, "sensitive") || len(result.Items) != 0 {
			t.Fatal("wrong permission or partial data", result)
		}
	}
	if count.Load() != 3 {
		t.Fatal("expected a paginated and a single page request")
	}
	stale := p
	stale.Host = "changed"
	if callResources(t, s, stale, "nodes").Stage != "session" {
		t.Fatal("stale profile accepted")
	}
	closeSession()
	if callResources(t, s, p, "nodes").Stage != "session" || count.Load() != 3 {
		t.Fatal("used inactive client")
	}
}

func TestResourceCancellationScopes(t *testing.T) {
	started := make(chan struct{}, 2)
	s, p, endSession := resourceFixture(t, func(w http.ResponseWriter, r *http.Request) {
		if strings.HasSuffix(r.URL.Path, "/namespaces") {
			fmt.Fprint(w, `{"kind":"NamespaceList","items":[]}`)
			return
		}
		started <- struct{}{}
		<-r.Context().Done()
	})
	for _, mode := range []string{"caller", "session"} {
		ctx, cancel := context.WithCancel(t.Context())
		done := make(chan resourceResult, 1)
		go func() { done <- s.resources(ctx, p, "nodes") }()
		select {
		case <-started:
		case <-time.After(2 * time.Second):
			cancel()
			t.Fatal("node request did not start")
		}
		// Another page can still load while this node request is hanging.
		if res := callResources(t, s, p, "namespaces"); res.Error != "" || len(res.Items) != 0 {
			cancel()
			t.Fatal(res)
		}
		want := "api"
		if mode == "caller" {
			cancel()
		} else {
			endSession()
			want = "session"
		}
		select {
		case res := <-done:
			if res.Stage != want {
				cancel()
				t.Fatal(res)
			}
		case <-time.After(2 * time.Second):
			cancel()
			t.Fatalf("cancel by %s did not propagate", mode)
		}
		cancel()
	}
}

func TestResourceRebindDiscardsOldResponse(t *testing.T) {
	started, release := make(chan struct{}), make(chan struct{})
	s, p, _ := resourceFixture(t, func(w http.ResponseWriter, r *http.Request) {
		close(started)
		<-release
		fmt.Fprint(w, `{"kind":"NodeList","items":[{"metadata":{"name":"old"}}]}`)
	})
	done := make(chan resourceResult, 1)
	go func() { done <- s.resources(t.Context(), p, "nodes") }()
	select {
	case <-started:
	case <-time.After(2 * time.Second):
		close(release)
		t.Fatal("request did not start")
	}
	// Same profile, same HTTP transport, but a re-list has replaced the binding.
	s.mu.Lock()
	sub := s.active[p.ID]
	next := *sub.live
	sub.live = &next
	s.active[p.ID] = sub
	s.mu.Unlock()
	close(release)
	if result := <-done; result.Stage != "session" || len(result.Items) != 0 {
		t.Fatal("previous-generation results escaped", result)
	}
}
