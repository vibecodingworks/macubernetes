package main

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"io"
	"net/http"
	"reflect"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/vibecodingworks/macubernetes/engine/pb"
)

const (
	oldOpaqueCanary = "local-test-original-opaque-value"
	newOpaqueCanary = "local-test-updated-opaque-value"
)

func opaqueValue(text string) *string {
	value := base64.StdEncoding.EncodeToString([]byte(text))
	return &value
}

// The fixture never logs bodies or interpolates a local value into a failure.
type opaqueFixture struct {
	t                       *testing.T
	mu                      sync.Mutex
	reads, previews, writes int
	mode                    string
	applied                 bool
}

func newOpaqueFixture(t *testing.T) (*server, secretRequest, *opaqueFixture) {
	t.Helper()
	fixture := &opaqueFixture{t: t}
	s, profile, _ := resourceFixture(t, fixture.serve)
	q := secretRequest{Profile: profile, Namespace: profile.Namespace, Name: "demo", UID: "demo-uid", ResourceVersion: "42", Action: "edit",
		Edits: []secretEdit{{Key: "updated", Operation: "update", Value: opaqueValue(newOpaqueCanary)},
			{Key: "empty", Operation: "add", Value: opaqueValue("")}, {Key: "remove", Operation: "remove"}}}
	return s, q, fixture
}

func (f *opaqueFixture) serve(w http.ResponseWriter, r *http.Request) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if r.URL.Path != "/prefix/api/v1/namespaces/development/secrets/demo" {
		f.t.Error("unexpected Secret path")
		http.NotFound(w, r)
		return
	}
	mock := map[string][]byte{"updated": []byte(oldOpaqueCanary), "keep": []byte(oldOpaqueCanary), "remove": []byte(oldOpaqueCanary)}
	meta := map[string]any{"uid": "demo-uid", "name": "demo", "namespace": "development", "resourceVersion": "42", "annotations": map[string]string{"note": oldOpaqueCanary}}
	if r.Method == "GET" {
		f.reads++
	} else {
		if r.Method != "PATCH" || r.Header.Get("Content-Type") != "application/merge-patch+json" {
			f.t.Error("unexpected Secret patch")
		}
		raw, _ := io.ReadAll(r.Body)
		defer clear(raw)
		if strings.Contains(string(raw), *opaqueValue(oldOpaqueCanary)) || strings.Contains(string(raw), oldOpaqueCanary) {
			f.t.Error("sent existing values")
		}
		var patch struct {
			Metadata map[string]string
			Data     map[string]*string
		}
		if json.Unmarshal(raw, &patch) != nil || len(patch.Metadata) != 2 || patch.Metadata["uid"] != "demo-uid" || patch.Metadata["resourceVersion"] != "42" ||
			len(patch.Data) != 3 || patch.Data["empty"] == nil || *patch.Data["empty"] != "" || patch.Data["updated"] == nil || *patch.Data["updated"] != *opaqueValue(newOpaqueCanary) {
			f.t.Error("missing preconditions or unintended values")
		}
		if val, found := patch.Data["remove"]; !found || val != nil {
			f.t.Error("removal was not explicit null")
		}
		if r.URL.Query().Get("dryRun") == "All" {
			f.previews++
		} else {
			f.writes++
			f.applied = true
		}
		if f.mode == "denied" {
			http.Error(w, oldOpaqueCanary, 403)
			return
		}
		if f.mode == "redirect" {
			http.Redirect(w, r, "/unexpected", 307)
			return
		}
		if f.mode == "lost" && f.applied {
			panic(http.ErrAbortHandler)
		}
	}
	if r.Method != "GET" || f.applied {
		meta["resourceVersion"] = "43"
		mock["empty"] = []byte{}
		mock["updated"] = []byte(newOpaqueCanary)
		delete(mock, "remove")
		if f.mode == "unexpected-data" {
			mock["keep"] = []byte(newOpaqueCanary)
		}
		if f.mode == "unexpected-label" {
			meta["labels"] = map[string]string{"changed": "yes"}
		}
	}
	json.NewEncoder(w).Encode(map[string]any{"apiVersion": "v1", "kind": "Secret", "metadata": meta, "type": "Opaque", "data": mock})
}

func (f *opaqueFixture) set(mode string) { f.mu.Lock(); defer f.mu.Unlock(); f.mode = mode }
func (f *opaqueFixture) counts(t *testing.T, previews, writes int) {
	t.Helper()
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.previews != previews || f.writes != writes {
		t.Fatal("unexpected mutation count", f.previews, f.writes)
	}
}

func opaqueCall(t *testing.T, s *server, command string, q secretRequest) secretResult {
	t.Helper()
	r, err := s.Call(t.Context(), testRequest(t, command, q))
	if err != nil || r.Error != "" {
		t.Fatal("opaque RPC failed")
	}
	for _, marker := range []string{oldOpaqueCanary, newOpaqueCanary, *opaqueValue(oldOpaqueCanary), *opaqueValue(newOpaqueCanary)} {
		if strings.Contains(r.Payload, marker) {
			t.Fatal("opaque RPC disclosed data")
		}
	}
	var out secretResult
	var wire map[string]any
	if json.Unmarshal([]byte(r.Payload), &out) != nil || json.Unmarshal([]byte(r.Payload), &wire) != nil {
		t.Fatal("invalid response")
	}
	for _, key := range []string{"state", "stage", "error", "hint", "token", "expires", "resourceVersion", "keys", "added", "updated", "removed"} {
		if wire[key] == nil {
			t.Fatal("missing reply field", key)
		}
	}
	return out
}

func opaquePreview(t *testing.T, s *server, q secretRequest) secretRequest {
	t.Helper()
	reply := opaqueCall(t, s, "previewSecret", q)
	if reply.State != "preview" || reply.ResourceVersion != q.ResourceVersion || reply.Expires <= time.Now().Unix() ||
		!slices.Equal(reply.Keys, []string{"keep", "remove", "updated"}) || !slices.Equal(reply.Added, []string{"empty"}) ||
		!slices.Equal(reply.Updated, []string{"updated"}) || !slices.Equal(reply.Removed, []string{"remove"}) {
		t.Fatal("incorrect key delta", reply.Stage)
	}
	q.Token = reply.Token
	q.Confirmation = q.Namespace + "/" + q.Name
	return q
}

func TestOpaqueBoundSingleUse(t *testing.T) {
	s, q, f := newOpaqueFixture(t)
	identity := q
	identity.Edits = nil
	if r := opaqueCall(t, s, "secretKeys", identity); r.State != "loaded" || r.ResourceVersion != "42" || len(r.Keys) != 3 {
		t.Fatal("key lookup failed")
	}
	q = opaquePreview(t, s, q)
	for _, alter := range []func(*secretRequest){
		func(q *secretRequest) { q.Confirmation = "demo" },
		func(q *secretRequest) { q.UID = "replacement" },
		func(q *secretRequest) { q.ResourceVersion = "43" },
		func(q *secretRequest) { q.Profile.Host = "other" },
		func(q *secretRequest) { q.Name = "other" },
		func(q *secretRequest) { q.Edits[0].Value = opaqueValue("different") },
	} {
		invalid := q
		invalid.Edits = slices.Clone(q.Edits)
		alter(&invalid)
		if r := opaqueCall(t, s, "commitSecret", invalid); r.State != "error" {
			t.Fatal("wrong confirmation or altered input accepted")
		}
	}
	f.counts(t, 1, 0)
	var committed atomic.Int32
	var wg sync.WaitGroup
	request := testRequest(t, "commitSecret", q)
	for range 12 {
		wg.Go(func() {
			if r := s.opaque(t.Context(), "commitSecret", request.Payload); r.State == "committed" {
				committed.Add(1)
			}
		})
	}
	wg.Wait()
	if committed.Load() != 1 {
		t.Fatal("unsafe concurrent submission")
	}
	f.counts(t, 1, 1)
	q.Edits = nil
	if r := opaqueCall(t, s, "checkSecret", q); r.State != "verified" {
		t.Fatal("read-only verification failed")
	}
	s.mu.Lock()
	receipt := s.secretPlans[q.Token]
	s.mu.Unlock()
	if !receipt.spent || receipt.edits != [32]byte{} || time.Until(receipt.expires) < 19*time.Minute {
		t.Fatal("incorrect receipt lifetime or retained input")
	}
	// The only long-lived fields must be fixed-size fingerprints and lifetime
	// bookkeeping. Avoid introducing editable data or a strong client pointer.
	rt := reflect.TypeOf(receipt)
	for i := range rt.NumField() {
		field := rt.Field(i)
		switch field.Type.Kind() {
		case reflect.String, reflect.Map, reflect.Slice, reflect.Pointer, reflect.Interface:
			t.Fatal("unsafe receipt storage", field.Name)
		}
	}
}

func TestOpaqueValidationAndProtection(t *testing.T) {
	s, q, f := newOpaqueFixture(t)
	bad := "invalid!"
	for _, edit := range []secretEdit{
		{Key: "..bad", Operation: "add", Value: opaqueValue("value")},
		{Key: "keep", Operation: "add", Value: opaqueValue("value")},
		{Key: "invalid", Operation: "update", Value: opaqueValue("value")},
		{Key: "invalid", Operation: "add", Value: &bad},
		{Key: "missing", Operation: "add"},
		{Key: "keep", Operation: "remove", Value: opaqueValue("value")},
		{Key: "large", Operation: "add", Value: opaqueValue(strings.Repeat("a", 512<<10+1))},
	} {
		q.Edits = []secretEdit{edit}
		if r := opaqueCall(t, s, "previewSecret", q); r.Stage != "validation" {
			t.Fatal("invalid edit accepted")
		}
	}
	q.Edits = []secretEdit{{Key: "keep", Operation: "remove"}, {Key: "keep", Operation: "remove"}}
	if r := opaqueCall(t, s, "previewSecret", q); r.Stage != "validation" {
		t.Fatal("duplicate key")
	}
	q.Edits = []secretEdit{{Key: "keep", Operation: "remove"}, {Key: "remove", Operation: "remove"}, {Key: "updated", Operation: "remove"}}
	if r := opaqueCall(t, s, "previewSecret", q); r.Stage != "validation" {
		t.Fatal("empty object")
	}
	f.counts(t, 0, 0)
	target := secretTarget{secretRequest: q}
	for _, entry := range [][2]string{{"meta.helm.sh/release-name", "test"}, {"owner", "Helm"}, {"app.kubernetes.io/managed-by", "Helm"},
		{"kubernetes.io/service-account.name", "test"}, {"macubernetes.io/protect-delete", "true"}, {"external-secrets.io/type", "test"}} {
		o := opaqueObject{mutationStatus: mutationStatus{APIVersion: "v1", Kind: "Secret"}, Type: "Opaque"}
		o.Metadata.UID, o.Metadata.ResourceVersion, o.Metadata.Name, o.Metadata.Namespace = q.UID, q.ResourceVersion, q.Name, q.Namespace
		o.Metadata.Annotations = map[string]string{entry[0]: entry[1]}
		if bad := target.validateObject(o, false); bad == nil || bad.stage != "protected" {
			t.Fatal("unsafe managed object")
		}
	}
}

func TestOpaqueFailuresAndUncertainty(t *testing.T) {
	for _, mode := range []string{"denied", "lost", "redirect", "unexpected-data", "unexpected-label"} {
		t.Run(mode, func(t *testing.T) {
			s, q, f := newOpaqueFixture(t)
			if mode != "lost" {
				f.set(mode)
				if r := opaqueCall(t, s, "previewSecret", q); r.State != "error" || r.Token != "" {
					t.Fatal("bad dry run accepted")
				}
				f.set("")
			}
			q = opaquePreview(t, s, q)
			f.set(mode)
			result := opaqueCall(t, s, "commitSecret", q)
			switch mode {
			case "denied":
				if result.Stage != "rbac" {
					t.Fatal("expected RBAC failure")
				}
			case "redirect":
				if result.State != "error" {
					t.Fatal("redirect accepted")
				}
			default:
				if result.State != "ambiguous" {
					t.Fatal("expected ambiguous state")
				}
			}
			if r := opaqueCall(t, s, "commitSecret", q); r.Stage != "stale" {
				t.Fatal("replayed operation")
			}
			if mode == "lost" {
				q.Edits = nil
				if r := opaqueCall(t, s, "checkSecret", q); r.State != "verified" {
					t.Fatal("readback failed")
				}
				f.counts(t, 1, 1)
			} else {
				f.counts(t, 2, 1)
			}
		})
	}
}

func TestOpaqueCancellationAndGeneration(t *testing.T) {
	s, q, f := newOpaqueFixture(t)
	if _, err := s.Call(t.Context(), &pb.Request{Command: "secretKeys", Payload: "{}"}); err == nil {
		t.Fatal("missing auth")
	}
	q = opaquePreview(t, s, q)
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if r := s.opaque(ctx, "commitSecret", testRequest(t, "commitSecret", q).Payload); r.State != "error" {
		t.Fatal("canceled write")
	}
	q = opaquePreview(t, s, q)
	s.mu.Lock()
	sub := s.active[q.Profile.ID]
	replacement := *sub.live
	sub.live = &replacement
	s.active[q.Profile.ID] = sub
	s.mu.Unlock()
	if r := opaqueCall(t, s, "commitSecret", q); r.State != "error" {
		t.Fatal("cross-generation write")
	}
	f.counts(t, 2, 0)
}

func TestOpaqueBatchAndBodyBounds(t *testing.T) {
	raw := []byte(newOpaqueCanary)
	body := &opaqueBody{remaining: raw}
	var prefix [2]byte
	if n, err := body.Read(prefix[:]); n != 2 || err != nil || raw[0] != 0 || raw[1] != 0 {
		t.Fatal("consumed prefix not cleared")
	}
	body.Close()
	for _, b := range raw {
		if b != 0 {
			t.Fatal("request buffer not cleared")
		}
	}
	var edits secretEdits
	if json.Unmarshal([]byte("["+strings.Repeat("{},", 64)+"{}]"), &edits) == nil || len(edits) > 64 {
		t.Fatal("unbounded input")
	}
	if json.Unmarshal([]byte(`[{"key":"key","operation":"add","extra":"ignored"}]`), &edits) == nil {
		t.Fatal("unknown edit field")
	}
	s, q, f := newOpaqueFixture(t)
	s.secretBusy = 4
	if r := opaqueCall(t, s, "previewSecret", q); r.Stage != "session" {
		t.Fatal("busy limit bypass")
	}
	f.counts(t, 0, 0)
}
