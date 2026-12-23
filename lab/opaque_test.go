package main

import (
	"context"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"io"
	"maps"
	"os"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/vibecodingworks/macubernetes/engine/pb"
)

type opaqueResult struct {
	State, Stage, Token, ResourceVersion string
	Keys, Added, Updated, Removed        []string
	Expires                              int64
}

// All temporary input values are generated in RAM. No test output includes
// an RPC body, API body, key contents, credentials or a server error string.
type opaqueProbe struct {
	client         engineClient
	plain, encoded [3]string
	mu             sync.Mutex
	buffer         string
	leaked         bool
}

func newOpaqueProbe() *opaqueProbe {
	probe := new(opaqueProbe)
	for i := range probe.plain {
		probe.plain[i] = rand.Text()
		probe.encoded[i] = base64.StdEncoding.EncodeToString([]byte(probe.plain[i]))
	}
	return probe
}

func (a *opaqueProbe) sensitive(s string) bool {
	for i, marker := range a.plain {
		if strings.Contains(s, marker) || strings.Contains(s, a.encoded[i]) {
			return true
		}
	}
	return false
}

func (a *opaqueProbe) Write(p []byte) (int, error) {
	a.mu.Lock()
	defer a.mu.Unlock()
	a.buffer += string(p)
	a.leaked = a.leaked || a.sensitive(a.buffer)
	if len(a.buffer) > 128 {
		a.buffer = a.buffer[len(a.buffer)-128:]
	}
	return len(p), nil
}

func (a *opaqueProbe) checkLog(t *testing.T) {
	t.Helper()
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.leaked {
		t.Fatal("sensitive input detected in lab or engine output")
	}
}

func (a *opaqueProbe) call(t *testing.T, command string, q obj, want, stage string) opaqueResult {
	t.Helper()
	data, err := json.Marshal(q)
	if err != nil {
		t.Fatal("unable to encode opaque request")
	}
	defer clear(data)
	ctx, cancel := context.WithTimeout(t.Context(), 14*time.Second)
	defer cancel()
	m, err := a.client.Call(ctx, &pb.Request{Token: a.client.token, Command: command, Payload: string(data)})
	if err != nil || m.Error != "" {
		t.Fatal(command, "RPC failed")
	}
	if a.sensitive(m.Payload) {
		t.Fatal(command, "exposed Secret contents")
	}
	var r opaqueResult
	if json.Unmarshal([]byte(m.Payload), &r) != nil {
		t.Fatal(command, "invalid schema")
	}
	if r.State != want || (stage != "*" && r.Stage != stage) {
		// State and stage are fixed enums. Never echo remote text.
		t.Fatalf("%s: expected %s (%s), got %s (%s)", command, want, stage, r.State, r.Stage)
	}
	if want == "preview" && (r.Token == "" || r.Expires <= time.Now().Unix()) {
		t.Fatal("invalid preview receipt")
	}
	return r
}

func (a *opaqueProbe) confirm(t *testing.T, q obj) obj {
	t.Helper()
	receipt := a.call(t, "previewSecret", q, "preview", "")
	out := maps.Clone(q)
	out["token"] = receipt.Token
	out["confirmation"] = q["namespace"].(string) + "/" + q["name"].(string)
	return out
}

func (a *opaqueProbe) create(p obj, name string) obj {
	return obj{"profile": p, "namespace": "default", "name": name, "action": "create", "edits": []obj{
		{"key": "first", "operation": "add", "valueBase64": a.encoded[0]},
		{"key": "spare", "operation": "add", "valueBase64": a.encoded[1]},
	}}
}

func (a *opaqueProbe) find(t *testing.T, p obj, name string, exists bool) obj {
	t.Helper()
	rows := a.client.extra(t, "secrets", obj{"profile": p, "namespace": "default"}, "").Items
	for _, row := range rows {
		if row.Name != name {
			continue
		}
		if !exists || row.Helm || row.UID == "" {
			t.Fatal("unexpected secret identity")
		}
		return obj{"profile": p, "namespace": row.Namespace, "name": row.Name, "uid": row.UID}
	}
	if exists {
		t.Fatal("missing Secret metadata")
	}
	return nil
}

func opaqueSetup(t *testing.T) (*lab, *opaqueProbe, obj, obj) {
	t.Helper()
	bin := os.Getenv("KH_ENGINE")
	if bin == "" {
		t.Skip("set KH_ENGINE for isolated Opaque Secret tests")
	}
	a := newOpaqueProbe()
	l, err := setup(t.TempDir(), 20, a)
	if err != nil {
		t.Fatal("failed to initialize synthetic clusters")
	}
	t.Cleanup(func() { a.checkLog(t) })
	t.Cleanup(l.close)
	a.client = startEngineWithLog(t, bin, l, a)
	ctx, cancel := context.WithCancel(t.Context())
	t.Cleanup(cancel)
	ssh := l.tunnelProfile("opaque-ssh")
	direct := obj{"id": "opaque-direct", "file": l.files.Kubeconfig, "context": "direct-lab", "namespace": "default"}
	for _, p := range []obj{ssh, direct} {
		a.client.subscribe(t, ctx, p).wait(t, "online", 8*time.Second)
	}
	return l, a, ssh, direct
}

func TestEngineOpaqueLifecycle(t *testing.T) {
	l, a, ssh, direct := opaqueSetup(t)
	const name = "macubernetes-qa-opaque"
	for _, tc := range []struct {
		profile obj
		id      string
	}{{ssh, "tunnel"}, {direct, "direct"}} {
		q := a.create(tc.profile, name)
		create := a.confirm(t, q)
		a.find(t, tc.profile, name, false)
		a.call(t, "commitSecret", create, "committed", "")
		identity := a.find(t, tc.profile, name, true)
		if tc.id == "tunnel" {
			a.find(t, direct, name, false)
		}
		old := a.call(t, "secretKeys", identity, "loaded", "")
		if old.ResourceVersion == "" || !slices.Equal(old.Keys, []string{"first", "spare"}) {
			t.Fatal("incorrect keys after create")
		}
		edit := maps.Clone(identity)
		edit["resourceVersion"], edit["action"] = old.ResourceVersion, "edit"
		edit["edits"] = []obj{
			{"key": "first", "operation": "update", "valueBase64": a.encoded[2]},
			{"key": "spare", "operation": "remove"},
			{"key": "empty", "operation": "add", "valueBase64": ""},
		}
		preview := a.call(t, "previewSecret", edit, "preview", "")
		if !slices.Equal(preview.Added, []string{"empty"}) || !slices.Equal(preview.Updated, []string{"first"}) || !slices.Equal(preview.Removed, []string{"spare"}) {
			t.Fatal("incomplete key-only diff")
		}
		if a.call(t, "secretKeys", identity, "loaded", "").ResourceVersion != old.ResourceVersion {
			t.Fatal("dry run persisted data")
		}
		edit["token"], edit["confirmation"] = preview.Token, "default/"+name
		a.call(t, "commitSecret", edit, "committed", "")
		stored, code := l.readSecret(tc.id, "default", name, "normal", "", "")
		fields, _ := stored["data"].(obj)
		if code != 200 || fields["first"] != a.encoded[2] || fields["empty"] != "" || len(fields) != 2 {
			t.Fatal("unexpected edited Secret contents")
		}
		latest := a.call(t, "secretKeys", identity, "loaded", "")
		if latest.ResourceVersion == old.ResourceVersion || !slices.Equal(latest.Keys, []string{"empty", "first"}) {
			t.Fatal("incorrect keys after edit")
		}
		remove := maps.Clone(identity)
		remove["resourceVersion"], remove["action"] = latest.ResourceVersion, "delete"
		deletion := a.confirm(t, remove)
		a.find(t, tc.profile, name, true)
		a.call(t, "commitSecret", deletion, "committed", "")
		a.find(t, tc.profile, name, false)
	}
	if l.opaque.previews.Load() != 6 || l.opaque.commits.Load() != 6 {
		t.Fatal("unexpected number of writes")
	}
}

func TestOpaquePreconditionRace(t *testing.T) {
	l, err := setup(t.TempDir(), 20, io.Discard)
	if err != nil {
		t.Fatal("failed to initialize synthetic clusters")
	}
	t.Cleanup(l.close)
	before, code := l.readSecret("direct", "default", "demo-settings", "normal", "", "")
	if code != 200 {
		t.Fatal("missing synthetic Secret")
	}
	meta := before["metadata"].(obj)
	patch := obj{"metadata": obj{"uid": meta["uid"], "resourceVersion": meta["resourceVersion"]}, "data": obj{"first": newOpaqueProbe().encoded[0]}}
	done := make(chan int, 2)
	for range 2 {
		go func() {
			_, status := l.commitSecret("direct", "PATCH", "default", "demo-settings", patch, false)
			done <- status
		}()
	}
	first, second := <-done, <-done
	if min(first, second) != 200 || max(first, second) != 409 {
		t.Fatal("expected exactly one conditional write")
	}
}

func TestEngineOpaqueGuards(t *testing.T) {
	l, a, ssh, direct := opaqueSetup(t)
	identity := a.find(t, ssh, "demo-settings", true)
	keys := a.call(t, "secretKeys", identity, "loaded", "")
	remove := maps.Clone(identity)
	remove["action"], remove["resourceVersion"] = "delete", keys.ResourceVersion
	for _, mode := range []string{"secret-immutable", "secret-owned", "secret-protected", "secret-nonopaque", "secret-helm", "secret-managed", "secret-finalizer"} {
		l.setMode(t, mode)
		a.call(t, "secretKeys", identity, "error", "protected")
		a.call(t, "previewSecret", remove, "error", "protected")
		a.call(t, "secretKeys", a.find(t, direct, "demo-settings", true), "loaded", "")
	}
	l.setMode(t, "normal")
	for _, name := range []string{"sh.helm.release.v1.demo.v1", "default-token-example", "bootstrap-token-example"} {
		a.call(t, "previewSecret", a.create(ssh, name), "error", "protected")
	}
	for _, ns := range []string{"kube-system", "system", "openshift", "platform-system"} {
		q := a.create(ssh, "blocked")
		q["namespace"] = ns
		a.call(t, "previewSecret", q, "error", "protected")
	}
	q := a.create(direct, "blocked")
	q["namespace"] = "platform"
	a.call(t, "previewSecret", q, "error", "validation")
	changed := maps.Clone(remove)
	changed["uid"] = "different"
	a.call(t, "previewSecret", changed, "error", "stale")
	invalid := a.create(ssh, "invalid-request")
	invalid["edits"] = make([]obj, 65)
	a.call(t, "previewSecret", invalid, "error", "validation")
	invalid["edits"] = []obj{{"operation": "add", "key": "bad/key", "valueBase64": a.encoded[0]}}
	a.call(t, "previewSecret", invalid, "error", "validation")
	if l.opaque.previews.Load() != 0 || l.opaque.commits.Load() != 0 {
		t.Fatal("protected operation sent a write")
	}
	l.setMode(t, "secret-mutated")
	a.call(t, "previewSecret", a.create(ssh, "unexpected-admission"), "error", "protected")
	l.setMode(t, "normal")
	a.find(t, ssh, "unexpected-admission", false)
	preview := a.confirm(t, a.create(ssh, "wrong-input"))
	preview["confirmation"] = "platform/wrong-input"
	a.call(t, "commitSecret", preview, "error", "validation")
	preview["confirmation"] = "default/wrong-input"
	preview["edits"].([]obj)[1]["valueBase64"] = a.encoded[2]
	a.call(t, "commitSecret", preview, "error", "stale")
	if l.opaque.commits.Load() != 0 {
		t.Fatal("unconfirmed or modified operation sent a write")
	}
}

func TestEngineOpaqueFailures(t *testing.T) {
	l, a, ssh, _ := opaqueSetup(t)
	identity := a.find(t, ssh, "demo-settings", true)
	before := a.call(t, "secretKeys", identity, "loaded", "")
	edit := maps.Clone(identity)
	edit["action"], edit["resourceVersion"] = "edit", before.ResourceVersion
	edit["edits"] = []obj{{"operation": "add", "key": "added", "valueBase64": a.encoded[2]}}
	l.setMode(t, "write-forbidden")
	a.call(t, "previewSecret", edit, "error", "rbac")
	l.setMode(t, "normal")
	for _, tc := range []struct {
		mode, stage string
		attempts    int64
	}{
		{"write-forbidden", "rbac", 1}, {"write-conflict", "stale", 1}, {"write-missing", "stale", 1},
		{"write-stale", "stale", 0}, {"reveal-replaced", "stale", 0},
	} {
		confirmation := a.confirm(t, edit)
		commits := l.opaque.commits.Load()
		l.setMode(t, tc.mode)
		a.call(t, "commitSecret", confirmation, "error", tc.stage)
		l.setMode(t, "normal")
		if l.opaque.commits.Load()-commits != tc.attempts || a.call(t, "secretKeys", identity, "loaded", "").ResourceVersion != before.ResourceVersion {
			t.Fatal("unexpected retries or change after rejection", tc.mode)
		}
	}
	// Deliberately lose a response after a successful create, update and
	// delete. The new object's UID cannot be inferred from a lost response.
	for _, action := range []string{"create", "edit", "delete"} {
		var q obj
		switch action {
		case "create":
			q = a.create(ssh, "lost-create")
		case "edit":
			q = edit
		case "delete":
			q = maps.Clone(identity)
			q["action"], q["resourceVersion"] = "delete", a.call(t, "secretKeys", identity, "loaded", "").ResourceVersion
		}
		preview := a.confirm(t, q)
		commits := l.opaque.commits.Load()
		l.setMode(t, "write-unknown")
		a.call(t, "commitSecret", preview, "ambiguous", "ambiguous")
		l.setMode(t, "normal")
		check := maps.Clone(preview)
		delete(check, "confirmation")
		delete(check, "edits")
		want := "verified"
		if action == "create" {
			want = "unverified"
		}
		a.call(t, "checkSecret", check, want, "*")
		a.call(t, "commitSecret", preview, "error", "stale")
		if l.opaque.commits.Load() != commits+1 {
			t.Fatal("unexpected retry after lost Secret response")
		}
	}
	a.find(t, ssh, "demo-settings", false)
	a.find(t, ssh, "lost-create", true)
}

func TestEngineOpaquePostflightAuth(t *testing.T) {
	l, a, ssh, direct := opaqueSetup(t)
	const name = "postflight-auth"
	l.setMode(t, "secret-postflight-unauthorized")
	create := a.confirm(t, a.create(ssh, name))
	a.find(t, ssh, name, false)
	result := a.call(t, "commitSecret", create, "ambiguous", "auth")
	if result.Token != "" || len(result.Keys)+len(result.Added)+len(result.Removed)+len(result.Updated) != 0 {
		t.Fatal("authentication failure exposed a preview")
	}
	a.find(t, ssh, name, true)
	a.find(t, direct, name, false)
	a.call(t, "commitSecret", create, "error", "stale")
	check := maps.Clone(create)
	delete(check, "confirmation")
	delete(check, "edits")
	// A later GET sees the created name, but cannot prove who created it.
	a.call(t, "checkSecret", check, "unverified", "")
	if l.opaque.previews.Load() != 1 || l.opaque.commits.Load() != 1 {
		t.Fatal("unexpected Secret write after postflight failure")
	}
}

func TestEngineOpaqueReplace(t *testing.T) {
	l, a, ssh, _ := opaqueSetup(t)
	const name = "recycled-name"
	create := a.create(ssh, name)
	a.call(t, "commitSecret", a.confirm(t, create), "committed", "")
	a.call(t, "previewSecret", create, "error", "stale")
	old := a.find(t, ssh, name, true)
	remove := maps.Clone(old)
	remove["action"], remove["resourceVersion"] = "delete", a.call(t, "secretKeys", old, "loaded", "").ResourceVersion
	first, second := a.confirm(t, remove), a.confirm(t, remove)
	a.call(t, "commitSecret", first, "committed", "")
	a.call(t, "commitSecret", a.confirm(t, create), "committed", "")
	fresh := a.find(t, ssh, name, true)
	if old["uid"] == fresh["uid"] {
		t.Fatal("a new UID is required after recreation")
	}
	commits := l.opaque.commits.Load()
	a.call(t, "commitSecret", second, "error", "stale")
	a.call(t, "secretKeys", old, "error", "stale")
	a.call(t, "secretKeys", fresh, "loaded", "")
	if l.opaque.commits.Load() != commits {
		t.Fatal("stale preview attempted to delete a replacement")
	}
}
