package main

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
)

func identityFixture(t *testing.T, f http.HandlerFunc) (*server, Profile, context.CancelFunc) {
	api := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.ProtoMajor != 2 {
			t.Error("expected HTTP/2")
		}
		f(w, r)
	}))
	api.EnableHTTP2 = true
	api.StartTLS()
	t.Cleanup(api.Close)
	p := Profile{ID: "synthetic", File: "not-accessed", Context: "fixture", Namespace: "demo"}
	ctx, cancel := context.WithCancel(t.Context())
	t.Cleanup(cancel)
	live := &activeClient{profile: p, lifetime: ctx, client: &kube{http: api.Client(), base: api.URL}}
	return &server{token: "test", active: map[string]subscription{p.ID: {generation: 1, live: live}}}, p, cancel
}

func TestSecretCreateChecksNamespace(t *testing.T) {
	for _, tc := range []struct{ mode, stage string }{
		{"denied", "rbac"}, {"missing", "stale"}, {"terminating", "stale"}, {"deleting", "stale"}, {"invalid", "api"}, {"replaced", "stale"}, {"during-create", "ambiguous"}, {"lost", "ambiguous"}, {"ok", ""},
	} {
		t.Run(tc.mode, func(t *testing.T) {
			var preview, submit, lookups atomic.Int32
			var replaced atomic.Bool
			s, p, _ := identityFixture(t, func(w http.ResponseWriter, r *http.Request) {
				if r.URL.Path == "/api/v1/namespaces/demo" && r.Method == "GET" {
					meta := map[string]string{"name": "demo", "uid": "old"}
					phase := "Active"
					switch tc.mode {
					case "denied":
						w.WriteHeader(403)
						return
					case "missing":
						w.WriteHeader(404)
						return
					case "terminating":
						phase = "Terminating"
					case "deleting":
						meta["deletionTimestamp"] = "2026-01-01T00:00:00Z"
					case "invalid":
						delete(meta, "uid")
					}
					if replaced.Load() {
						meta["uid"] = "replacement"
					}
					json.NewEncoder(w).Encode(map[string]any{"kind": "Namespace", "apiVersion": "v1", "metadata": meta, "status": map[string]string{"phase": phase}})
					return
				}
				if r.Method == "GET" {
					lookups.Add(1)
					w.WriteHeader(404)
					return
				}
				if r.URL.Path != "/api/v1/namespaces/demo/secrets" || r.Method != "POST" {
					t.Error("unexpected write")
					return
				}
				var secret map[string]any
				if json.NewDecoder(r.Body).Decode(&secret) != nil {
					t.Error("invalid create request")
					return
				}
				if r.URL.Query().Get("dryRun") == "All" {
					preview.Add(1)
				} else {
					submit.Add(1)
					if tc.mode == "during-create" {
						replaced.Store(true)
					}
					if tc.mode == "lost" {
						panic(http.ErrAbortHandler)
					}
				}
				fields(secret["metadata"])["uid"] = "api-assigned"
				fields(secret["metadata"])["resourceVersion"] = "7"
				w.WriteHeader(http.StatusCreated)
				json.NewEncoder(w).Encode(secret)
			})
			q := secretRequest{Profile: p, Namespace: "demo", Name: "fixture", Action: "create", Edits: []secretEdit{{Key: "message", Operation: "add", Value: opaqueValue("isolated-placeholder")}}}
			result := opaqueCall(t, s, "previewSecret", q)
			switch tc.mode {
			case "replaced", "during-create", "lost", "ok":
				if result.State != "preview" || preview.Load() != 1 {
					t.Fatal("missing preview", result.Stage)
				}
			default:
				if result.Stage != tc.stage || result.Token != "" || preview.Load() != 0 || submit.Load() != 0 {
					t.Fatal("namespace validation failed", result.Stage)
				}
				if tc.mode == "denied" && !strings.Contains(result.Error, "get namespaces") {
					t.Fatal("missing permission hint")
				}
				return
			}
			if tc.mode == "replaced" {
				replaced.Store(true)
			}
			q.Token = result.Token
			q.Confirmation = "demo/fixture"
			result = opaqueCall(t, s, "commitSecret", q)
			expected := int32(1)
			if tc.mode == "replaced" {
				expected = 0
			}
			if result.Stage != tc.stage || submit.Load() != expected || (tc.mode == "ok" && result.State != "committed") {
				t.Fatal("unsafe create", result.State, result.Stage, submit.Load())
			}
			if result = opaqueCall(t, s, "commitSecret", q); result.State != "error" || submit.Load() != expected {
				t.Fatal("replayed create")
			}
			replaced.Store(true)
			q.Edits = nil
			if result = opaqueCall(t, s, "checkSecret", q); result.State != "unverified" || result.Stage != "stale" || lookups.Load() != 0 {
				t.Fatal("cross-namespace verification", result.State, result.Stage)
			}
		})
	}
}

func TestHTTP2LostResponseAndGeneration(t *testing.T) {
	for _, action := range []string{"scale", "restart", "delete", "apply"} {
		t.Run(action, func(t *testing.T) {
			var writes atomic.Int32
			var cancel context.CancelFunc
			handler := func(w http.ResponseWriter, r *http.Request) {
				obj := decodeWorkload([]byte(strings.ReplaceAll(sampleWorkload, "development", "demo")))
				if r.Method == "GET" {
					json.NewEncoder(w).Encode(obj)
					return
				}
				raw, err := io.ReadAll(r.Body)
				if err != nil {
					t.Error("read failure")
					return
				}
				if r.URL.Query().Get("dryRun") == "All" {
					if action != "delete" {
						obj = workload(expectedFields(obj, decodeWorkload(raw)))
					}
					json.NewEncoder(w).Encode(obj)
					return
				}
				writes.Add(1)
				cancel()
				panic(http.ErrAbortHandler)
			}
			s, p, stop := identityFixture(t, handler)
			cancel = stop
			n := 4
			q := mutationRequest{Profile: p, Resource: "deployments", Namespace: "demo", Name: "web", UID: "u1", Replicas: &n, Action: action}
			if action == "apply" {
				q.YAML = strings.Replace(callMutation(t, s, "editDocument", q).Before, "web:v1", "web:v3", 1)
			}
			preview := callMutation(t, s, "previewMutation", q)
			if preview.State != "preview" {
				t.Fatalf("preview failed %s", preview.Stage)
			}
			q.Token = preview.Token
			q.Confirmation = "demo/web"
			result := callMutation(t, s, "commitMutation", q)
			s.mu.Lock()
			current := s.active[p.ID]
			fresh := *current.live
			fresh.lifetime = t.Context()
			current.generation++
			current.live = &fresh
			s.active[p.ID] = current
			s.mu.Unlock()
			replay := callMutation(t, s, "commitMutation", q)
			check := callMutation(t, s, "checkMutation", q)
			if writes.Load() != 1 || result.State != "ambiguous" || replay.State != "error" || check.State != "unverified" {
				t.Fatalf("wrong result %d %s %s %s", writes.Load(), result.State, replay.State, check.State)
			}
		})
	}
}
func TestGateway404AfterLostDelete(t *testing.T) {
	for _, resource := range []string{"deployments", "secrets"} {
		t.Run(resource, func(t *testing.T) {
			var waiting atomic.Bool
			var writes atomic.Int32
			s, p, _ := identityFixture(t, func(w http.ResponseWriter, r *http.Request) {
				if waiting.Load() {
					w.Header().Set("Content-Type", "text/html")
					w.WriteHeader(404)
					io.WriteString(w, "<html>temporary gateway route missing</html>")
					return
				}
				if r.Method == "GET" {
					if resource == "deployments" {
						io.WriteString(w, strings.ReplaceAll(sampleWorkload, "development", "demo"))
					} else {
						io.WriteString(w, `{"apiVersion":"v1","kind":"Secret","type":"Opaque","metadata":{"name":"web","namespace":"demo","uid":"u1","resourceVersion":"42"},"data":{"k":"eA=="}}`)
					}
					return
				}
				if r.URL.Query().Get("dryRun") == "All" {
					io.WriteString(w, `{"apiVersion":"v1","kind":"Status","status":"Success","details":{"name":"web","uid":"u1"}}`)
					return
				}
				writes.Add(1)
				// A proxy loses the response before reaching the API. The original
				// object still exists. Subsequent GET temporarily sees a route-level 404.
				waiting.Store(true)
				panic(http.ErrAbortHandler)
			})
			var commit, check string
			if resource == "deployments" {
				q := mutationRequest{Profile: p, Resource: resource, Namespace: "demo", Name: "web", UID: "u1", Action: "delete"}
				preview := callMutation(t, s, "previewMutation", q)
				q.Token = preview.Token
				q.Confirmation = "demo/web"
				commit = callMutation(t, s, "commitMutation", q).State
				check = callMutation(t, s, "checkMutation", q).State
			} else {
				q := secretRequest{Profile: p, Namespace: "demo", Name: "web", UID: "u1", ResourceVersion: "42", Action: "delete"}
				preview := opaqueCall(t, s, "previewSecret", q)
				q.Token = preview.Token
				q.Confirmation = "demo/web"
				commit = opaqueCall(t, s, "commitSecret", q).State
				check = opaqueCall(t, s, "checkSecret", q).State
			}
			t.Logf("%s: backend object still present, non-Kubernetes 404, commit=%s, verification=%s, writes=%d", resource, commit, check, writes.Load())
			if commit != "ambiguous" || check != "unverified" || writes.Load() != 1 {
				t.Error("gateway 404 was mistaken for object deletion")
			}
		})
	}
}

func TestDeleteVerificationRequiresExactStatus(t *testing.T) {
	for _, resource := range []string{"deployments", "statefulsets", "daemonsets", "secrets"} {
		t.Run(resource, func(t *testing.T) {
			group := "apps"
			if resource == "secrets" {
				group = ""
			}
			s, profile, _ := identityFixture(t, func(w http.ResponseWriter, r *http.Request) {
				details := map[string]any{"name": "web", "group": group, "kind": resource}
				obj := map[string]any{"apiVersion": "v1", "kind": "Status", "status": "Failure", "code": 404, "reason": "NotFound", "details": details}
				switch r.URL.Path {
				case "/name":
					details["name"] = "another"
				case "/group":
					details["group"] = "another"
				case "/kind":
					details["kind"] = "another"
				case "/uid":
					details["uid"] = "replacement"
				case "/reason":
					obj["reason"] = "Forbidden"
				case "/missing":
					delete(obj, "details")
				case "/code":
					obj["code"] = 403
				}
				w.Header().Set("Content-Type", "application/json")
				w.WriteHeader(404)
				json.NewEncoder(w).Encode(obj)
			})
			k := s.currentClient(profile).client
			for _, path := range []string{"name", "group", "kind", "uid", "reason", "missing", "code", "valid"} {
				_, bad := k.getMutationObject(t.Context(), k.base+"/"+path, group, resource, "web", "u1", statusIssue)
				if bad == nil || (bad.stage == "missing") != (path == "valid") {
					t.Error("bad object-level verification", path)
				}
			}
		})
	}
}
