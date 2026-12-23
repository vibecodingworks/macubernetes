package main

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/vibecodingworks/macubernetes/engine/pb"
)

const sampleWorkload = `{"kind":"Deployment","apiVersion":"apps/v1","metadata":{"uid":"u1","resourceVersion":"42","name":"web","namespace":"development","annotations":{"opaque":"top-level-canary"},"managedFields":[{"manager":"private-operator"}]},"spec":{"replicas":2,"template":{"metadata":{"labels":{"app":"web"}},"spec":{"containers":[{"name":"web","image":"fixture.invalid/web:v1"}]}}},"status":{"message":"server-canary"}}`

type mutationLab struct {
	t                 *testing.T
	mu                sync.Mutex
	obj               workload
	previews, commits int
	reads             int
	mode              string
}

func mutationFixture(t *testing.T, action string) (*server, mutationRequest, *mutationLab) {
	t.Helper()
	lab := &mutationLab{t: t, obj: decodeWorkload([]byte(sampleWorkload))}
	srv, p, _ := resourceFixture(t, lab.serve)
	n := 3
	q := mutationRequest{Profile: p, Namespace: "development", Name: "web", UID: "u1", Resource: "deployments", Action: action, Replicas: &n}
	return srv, q, lab
}

func (l *mutationLab) serve(w http.ResponseWriter, r *http.Request) {
	l.mu.Lock()
	defer l.mu.Unlock()
	if r.URL.Path != "/prefix/apis/apps/v1/namespaces/development/deployments/web" {
		l.t.Error("unexpected path", r.URL.Path)
		http.NotFound(w, r)
		return
	}
	if r.Method == "GET" {
		l.reads++
	}
	if l.obj == nil {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusNotFound)
		io.WriteString(w, `{"apiVersion":"v1","kind":"Status","status":"Failure","code":404,"reason":"NotFound","details":{"name":"web","kind":"deployments","group":"apps"}}`)
		return
	}
	if r.Method == "GET" {
		if l.mode == "stale" {
			l.obj.meta()["resourceVersion"] = "43"
		}
		if l.mode == "replaced" {
			l.obj.meta()["uid"] = "u2"
		}
		if l.mode == "masked" {
			l.obj.spec()["command"] = []string{"never-expose-canary"}
		}
		if l.mode == "protected" {
			fields(l.obj.meta()["annotations"])["macubernetes.io/protect"] = "true"
		}
		json.NewEncoder(w).Encode(l.obj)
		return
	}
	dry := r.URL.Query().Get("dryRun") == "All"
	raw, _ := io.ReadAll(r.Body)
	patch := decodeWorkload(raw)
	pre := patch.meta()
	if strings.Contains(string(raw), "canary") || r.URL.Query().Has("force") {
		l.t.Error("unsafe payload")
	}
	if dry {
		l.previews++
	} else {
		l.commits++
	}
	if r.Method == "DELETE" {
		pre = fields(patch["preconditions"])
		if dry != (patch["dryRun"] != nil) || patch["propagationPolicy"] != "Background" {
			l.t.Error("unsafe delete")
		}
	} else if r.Method != "PATCH" {
		l.t.Error("invalid write method")
	}
	if pre["uid"] != l.obj.meta()["uid"] || pre["resourceVersion"] != l.obj.version() {
		l.t.Error("missing preconditions")
	}
	if l.mode == "forbidden" {
		http.Error(w, "private-rbac", 403)
		return
	}
	if l.mode == "conflict" {
		http.Error(w, "private-conflict", 409)
		return
	}
	if l.mode == "redirect" {
		http.Redirect(w, r, "/other", 307)
		return
	}
	raw, _ = json.Marshal(l.obj)
	next := decodeWorkload(raw)
	switch r.Header.Get("Content-Type") {
	case "application/apply-patch+yaml":
		if r.URL.Query().Get("fieldManager") != "macubernetes" || r.URL.Query().Get("fieldValidation") != "Strict" {
			l.t.Error("apply options")
		}
		next["spec"] = patch["spec"]
		if l.mode == "removed" {
			delete(next.meta(), "annotations")
		}
	case "application/merge-patch+json":
		if n := patch.spec()["replicas"]; n != nil {
			next.spec()["replicas"] = n
		} else if stamp := patch.restartTime(); stamp != "" {
			fields(fields(next.spec()["template"])["metadata"])["annotations"] = map[string]any{restartAnnotation: stamp}
		} else {
			l.t.Error("unexpected patch")
		}
	case "application/json":
		if r.Method != "DELETE" {
			l.t.Error("unrecognized method")
		}
	default:
		l.t.Error("invalid content type")
	}
	switch l.mode {
	case "inject-env":
		containers := fields(fields(next.spec()["template"])["spec"])["containers"].([]any)
		fields(containers[0])["env"] = []any{map[string]any{"name": "new", "value": "private-canary"}}
	case "inject-owner":
		next.meta()["ownerReferences"] = []any{map[string]any{"name": "owner-canary"}}
	case "inject-label":
		next.meta()["labels"] = map[string]any{"unrelated": "label-canary"}
	case "inject-annotation":
		fields(next.meta()["annotations"])["added"] = "value-canary"
	case "inject-finalizer":
		next.meta()["finalizers"] = []any{"example.invalid/canary"}
	case "bookkeeping":
		next.meta()["generation"] = 14
		next.meta()["managedFields"] = []any{}
		next["status"] = map[string]any{"replicas": 23}
		if !dry {
			fields(next.meta()["annotations"])["deployment.kubernetes.io/revision"] = "2"
		}
	}
	if !dry {
		next.meta()["resourceVersion"] = "43"
		if r.Method == "DELETE" {
			l.obj = nil
		} else {
			l.obj = next
		}
		if l.mode == "unknown" {
			panic(http.ErrAbortHandler)
		}
		if l.mode == "wrong-response" {
			http.Error(w, "private-message", 200)
			return
		}
	}
	if r.Method == "DELETE" {
		io.WriteString(w, `{"apiVersion":"v1","kind":"Status","status":"Success","details":{"name":"web","uid":"u1"}}`)
	} else {
		json.NewEncoder(w).Encode(next)
	}
}

func (l *mutationLab) set(mode string) { l.mu.Lock(); defer l.mu.Unlock(); l.mode = mode }
func (l *mutationLab) expect(t *testing.T, previews, commits int) {
	t.Helper()
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.previews != previews || l.commits != commits {
		t.Fatal("unexpected write counts", l.previews, l.commits)
	}
}

func callMutation(t *testing.T, s *server, command string, q mutationRequest) mutationResult {
	t.Helper()
	resp, err := s.Call(t.Context(), testRequest(t, command, q))
	if err != nil {
		t.Fatal(err)
	}
	var result mutationResult
	if err = json.Unmarshal([]byte(resp.Payload), &result); err != nil {
		t.Fatal(err)
	}
	if strings.Contains(resp.Payload, "canary") || strings.Contains(resp.Payload, "private-") {
		t.Fatal("leaked content in result")
	}
	var fields map[string]any
	json.Unmarshal([]byte(resp.Payload), &fields)
	for _, k := range []string{"state", "stage", "error", "before", "after", "token", "expires", "resourceVersion", "hint"} {
		if _, ok := fields[k]; !ok {
			t.Fatal("missing response field", k)
		}
	}
	return result
}

func previewFixture(t *testing.T, s *server, q mutationRequest) mutationRequest {
	t.Helper()
	result := callMutation(t, s, "previewMutation", q)
	if result.State != "preview" || len(result.Token) != 64 || result.ResourceVersion != "42" || result.Before == result.After || result.Expires <= time.Now().Unix() {
		t.Fatal("invalid preview", result)
	}
	q.Token = result.Token
	q.ResourceVersion = result.ResourceVersion
	q.Confirmation = "development/web"
	return q
}

func TestMutationActions(t *testing.T) {
	for _, action := range []string{"scale", "restart", "delete", "apply"} {
		t.Run(action, func(t *testing.T) {
			s, q, lab := mutationFixture(t, action)
			if action == "apply" {
				loaded := callMutation(t, s, "editDocument", q)
				if loaded.State != "loaded" || loaded.ResourceVersion != "42" || strings.Contains(loaded.Before, "managedFields") {
					t.Fatal(loaded)
				}
				q.YAML = strings.Replace(loaded.Before, "web:v1", "web:v2", 1)
			}
			q = previewFixture(t, s, q)
			lab.expect(t, 1, 0)
			result := callMutation(t, s, "commitMutation", q)
			if result.State != "committed" || result.Hint == "" {
				t.Fatal(result)
			}
			if result = callMutation(t, s, "commitMutation", q); result.State != "error" {
				t.Fatal("replay succeeded")
			}
			if result = callMutation(t, s, "checkMutation", q); result.State != "verified" {
				t.Fatal(result)
			}
			lab.expect(t, 1, 1)
		})
	}
}

func TestMutationSingleUseAndBinding(t *testing.T) {
	s, q, lab := mutationFixture(t, "scale")
	q = previewFixture(t, s, q)
	n := 7
	for _, change := range []func(*mutationRequest){
		func(q *mutationRequest) { q.Name = "other" },
		func(q *mutationRequest) { q.Confirmation = "web" },
		func(q *mutationRequest) { q.Action = "delete" },
		func(q *mutationRequest) { q.UID = "another" },
		func(q *mutationRequest) { q.Profile.Host = "other" },
		func(q *mutationRequest) { q.Namespace = "other" },
		func(q *mutationRequest) { q.ResourceVersion = "1" },
		func(q *mutationRequest) { q.Resource = "statefulsets" },
		func(q *mutationRequest) { q.Replicas = &n },
	} {
		altered := q
		change(&altered)
		if result := callMutation(t, s, "commitMutation", altered); result.State != "error" {
			t.Fatal("binding bypass", result)
		}
	}
	lab.expect(t, 1, 0)
	var wg sync.WaitGroup
	var commits atomic.Int32
	for range 12 {
		wg.Go(func() {
			if s.mutate(t.Context(), "commitMutation", q).State == "committed" {
				commits.Add(1)
			}
		})
	}
	wg.Wait()
	if commits.Load() != 1 {
		t.Fatal("non-atomic receipt", commits.Load())
	}
	lab.expect(t, 1, 1)
}

func TestMutationErrors(t *testing.T) {
	for mode, stage := range map[string]string{"forbidden": "rbac", "conflict": "stale", "redirect": "api", "unknown": "ambiguous", "wrong-response": "ambiguous", "stale": "stale", "replaced": "stale", "expired": "stale", "generation": "session"} {
		t.Run(mode, func(t *testing.T) {
			s, q, lab := mutationFixture(t, "scale")
			q = previewFixture(t, s, q)
			lab.set(mode)
			want := 1
			switch mode {
			case "stale", "replaced":
				want = 0
			case "expired":
				plan := s.mutations[q.Token]
				plan.expires = time.Now().Add(-time.Second)
				s.mutations[q.Token] = plan
				want = 0
			case "generation":
				old := s.active[q.Profile.ID]
				fresh := *old.live
				old.live = &fresh
				s.active[q.Profile.ID] = old
				want = 0
			}
			result := callMutation(t, s, "commitMutation", q)
			if result.Stage != stage {
				t.Fatal(result)
			}
			if stage == "ambiguous" {
				if result.State != "ambiguous" {
					t.Fatal(result)
				}
				if checked := callMutation(t, s, "checkMutation", q); checked.State != "verified" {
					t.Fatal(checked)
				}
			}
			if replay := callMutation(t, s, "commitMutation", q); replay.State != "error" {
				t.Fatal("unsafe replay", replay)
			}
			lab.expect(t, 1, want)
		})
	}
}

func TestMutationPolicy(t *testing.T) {
	s, q, lab := mutationFixture(t, "apply")
	loaded := callMutation(t, s, "editDocument", q)
	for i, candidate := range []string{
		"kind: Secret\n", loaded.Before + "\n---\nkind: Deployment\n",
		loaded.Before + "\nstatus: {}\n", loaded.Before + "\nkind: Secret\n",
		strings.Replace(loaded.Before, "web:v1", redacted, 1),
		strings.Replace(loaded.Before, "web:v1", "fixture.invalid/token=canary", 1),
		strings.Replace(loaded.Before, "name: web", "name: other", 1),
		strings.Replace(loaded.Before, "uid: u1", "uid: u2", 1),
		strings.Replace(loaded.Before, "replicas: 2", "replicas: 10001", 1),
	} {
		q.YAML = candidate
		if result := callMutation(t, s, "previewMutation", q); result.State != "error" {
			t.Fatalf("unsafe YAML %d", i)
		}
	}
	lab.expect(t, 0, 0)
	lab.set("removed")
	q.YAML = strings.Replace(loaded.Before, "web:v1", "web:v2", 1)
	if r := callMutation(t, s, "previewMutation", q); r.Stage != "protected" {
		t.Fatal(r)
	}
	lab.set("masked")
	if r := callMutation(t, s, "editDocument", q); r.Stage != "protected" {
		t.Fatal(r)
	}
	lab.set("protected")
	q.Action = "delete"
	if r := callMutation(t, s, "previewMutation", q); r.Stage != "protected" {
		t.Fatal(r)
	}
	lab.expect(t, 1, 0)
}

func TestMutationUnauthorizedAndCanceled(t *testing.T) {
	s, q, lab := mutationFixture(t, "scale")
	if _, err := s.Call(t.Context(), &pb.Request{Command: "previewMutation", Payload: "{}"}); err == nil {
		t.Fatal("missing token accepted")
	}
	q = previewFixture(t, s, q)
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if r := s.mutate(ctx, "commitMutation", q); r.State != "error" {
		t.Fatal(r)
	}
	lab.expect(t, 1, 0)
	for _, name := range []string{"secrets", "pods", "replicasets", "../deployments", "deployments/status"} {
		q.Resource = name
		if r := callMutation(t, s, "previewMutation", q); r.Stage != "config" {
			t.Fatal(fmt.Sprintf("route accepted: %s", name))
		}
	}
}

func TestMutationDaemonSetAnnotation(t *testing.T) {
	object := func(kind, counter, extra string) workload {
		return workload{"kind": kind, "metadata": map[string]any{"annotations": map[string]any{"deprecated.daemonset.template.generation": counter, "extra": extra}}}
	}
	old := object("DaemonSet", "1", "original")
	if !preservesMetadata(old, object("DaemonSet", "2", "original")) {
		t.Fatal("generated counter blocked")
	}
	for _, next := range []workload{
		object("DaemonSet", "2", "modified"), object("Deployment", "2", "original"),
		object("DaemonSet", "3", "original"), object("DaemonSet", "02", "original"),
	} {
		if preservesMetadata(old, next) {
			t.Fatal("unexpected annotation change accepted")
		}
	}
}

func TestMutationNarrowPreview(t *testing.T) {
	for _, action := range []string{"scale", "restart"} {
		s, q, lab := mutationFixture(t, action)
		lab.set("masked")
		if action == "scale" {
			n := 10001
			invalid := q
			invalid.Replicas = &n
			if r := callMutation(t, s, "previewMutation", invalid); r.Stage != "validation" {
				t.Fatal("replica limit", r)
			}
			lab.expect(t, 0, 0)
		}
		result := callMutation(t, s, "previewMutation", q)
		if result.State != "preview" || strings.Contains(result.Before+result.After, "containers") {
			t.Fatal("unrelated spec exposed")
		}
		q.Token = result.Token
		q.Confirmation = "development/web"
		if r := callMutation(t, s, "commitMutation", q); r.State != "committed" {
			t.Fatal(r)
		}
		lab.expect(t, 1, 1)
	}
}

func TestMutationApplyPreservesProtection(t *testing.T) {
	obj := decodeWorkload([]byte(sampleWorkload))
	changed := decodeWorkload([]byte(sampleWorkload))
	obj.meta()["labels"] = map[string]any{"macubernetes.io/protect": "true"}
	if checkApplyPolicy(obj, changed) == nil {
		t.Fatal("removed protection label")
	}
	changed.meta()["labels"] = map[string]any{"macubernetes.io/protect": "false"}
	if checkApplyPolicy(obj, changed) == nil {
		t.Fatal("disabled protection label")
	}
	changed.meta()["labels"] = map[string]any{"macubernetes.io/protect": "true"}
	if checkApplyPolicy(obj, changed) != nil {
		t.Fatal("retained protection rejected")
	}
}

func TestMutationRejectsUnreviewedAdmission(t *testing.T) {
	for _, action := range []string{"scale", "restart"} {
		for _, mode := range []string{"inject-env", "inject-label", "inject-annotation", "inject-owner", "inject-finalizer"} {
			t.Run(action+"/"+mode, func(t *testing.T) {
				s, q, lab := mutationFixture(t, action)
				lab.set(mode)
				if r := callMutation(t, s, "previewMutation", q); r.Stage != "protected" || r.Token != "" || r.After != "" {
					t.Fatal("admission change not blocked", r)
				}
				lab.expect(t, 1, 0)
				lab.set("")
				q = previewFixture(t, s, q)
				lab.set(mode)
				if r := callMutation(t, s, "commitMutation", q); r.State != "ambiguous" {
					t.Fatal("unexpected write response accepted", r)
				}
				if r := callMutation(t, s, "checkMutation", q); r.State != "unverified" {
					t.Fatal("unexpected readback accepted", r)
				}
				lab.expect(t, 2, 1)
			})
		}
	}
}

func TestMutationBookkeepingAndReadback(t *testing.T) {
	for _, action := range []string{"apply", "scale", "restart"} {
		t.Run(action, func(t *testing.T) {
			s, q, lab := mutationFixture(t, action)
			lab.set("bookkeeping")
			if action == "apply" {
				doc := callMutation(t, s, "editDocument", q)
				q.YAML = strings.Replace(doc.Before, "replicas: 2", "replicas: 0", 1)
				if r := callMutation(t, s, "previewMutation", q); r.State != "preview" || !strings.Contains(r.Hint, "缩容至 0") {
					t.Fatal("missing zero replica warning", r)
				}
			}
			q = previewFixture(t, s, q)
			if r := callMutation(t, s, "commitMutation", q); r.State != "committed" {
				t.Fatal(r)
			}
			if r := callMutation(t, s, "checkMutation", q); r.State != "verified" {
				t.Fatal(r)
			}
			lab.mu.Lock()
			lab.obj.meta()["labels"] = map[string]any{"external": "new"}
			lab.mu.Unlock()
			if r := callMutation(t, s, "checkMutation", q); r.State != "unverified" {
				t.Fatal("ignored independent label change")
			}
		})
	}
}

func TestMutationReceiptIndependentExpiryAndCluster(t *testing.T) {
	s, q, lab := mutationFixture(t, "delete")
	q = previewFixture(t, s, q)
	s.mu.Lock()
	plan := s.mutations[q.Token]
	oldDeadline := plan.expires
	plan.expires = time.Now().Add(500 * time.Millisecond)
	s.mutations[q.Token] = plan
	s.mu.Unlock()
	lab.set("unknown")
	if r := callMutation(t, s, "commitMutation", q); r.State != "ambiguous" {
		t.Fatal(r)
	}
	// Model the original preview expiry racing with the user's confirmation.
	s.expireMutation(q.Token, oldDeadline)
	s.expireMutation(q.Token, plan.expires)
	s.mu.Lock()
	receipt, ok := s.mutations[q.Token]
	s.mu.Unlock()
	if !ok || receipt.active != nil || receipt.body != nil || time.Until(receipt.expires) < 19*time.Minute {
		t.Fatal("lost or unsafe receipt")
	}
	if r := callMutation(t, s, "checkMutation", q); r.State != "verified" {
		t.Fatal(r)
	}
	if r := callMutation(t, s, "commitMutation", q); r.Stage != "stale" {
		t.Fatal("receipt replayed", r)
	}
	// A reconnect can resolve the exact same path, context and profile to
	// a different cluster. A 404 there must not verify the old delete.
	lab.mu.Lock()
	reads := lab.reads
	lab.mu.Unlock()
	s.mu.Lock()
	sub := s.active[q.Profile.ID]
	fresh := *sub.live
	sub.live = &fresh
	s.active[q.Profile.ID] = sub
	s.mu.Unlock()
	if r := callMutation(t, s, "checkMutation", q); r.State != "unverified" || r.Stage != "session" {
		t.Fatal("verified across clusters", r)
	}
	lab.mu.Lock()
	if lab.reads != reads {
		t.Error("read from a different cluster")
	}
	lab.mu.Unlock()
	s.expireMutation(q.Token, receipt.expires)
	if r := callMutation(t, s, "checkMutation", q); r.State != "unverified" || r.Stage != "stale" {
		t.Fatal("expired receipt accepted", r)
	}
	lab.expect(t, 1, 1)
}
