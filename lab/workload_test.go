package main

import (
	"context"
	"encoding/json"
	"io"
	"maps"
	"os"
	"strings"
	"testing"
	"time"
)

type mutationResult struct {
	ReadDenied                                                 bool
	State, Stage, Error, ResourceVersion, Token, Before, After string
	Expires                                                    int64
}

func (c engineClient) change(t *testing.T, command string, q obj, state, stage string) mutationResult {
	t.Helper()
	body := c.call(t, command, q, 15*time.Second)
	var reply mutationResult
	if json.Unmarshal([]byte(body), &reply) != nil || reply.State != state || (stage != "*" && reply.Stage != stage) {
		t.Fatalf("%s %v/%v: want %s (%s), got %s (%s): %s", command, q["resource"], q["action"], state, stage, reply.State, reply.Stage, reply.Error)
	}
	return reply
}

func (c engineClient) preview(t *testing.T, q obj) obj {
	t.Helper()
	result := c.change(t, "previewMutation", q, "preview", "")
	if result.Token == "" || result.ResourceVersion == "" || result.Expires <= time.Now().Unix() || result.Before == "" {
		t.Fatal("preview omitted token, identity, expiration or previous YAML")
	}
	if q["action"] != "delete" && (result.After == "" || result.Before == result.After) {
		t.Fatal("preview omitted expected change")
	}
	confirm := maps.Clone(q)
	confirm["token"] = result.Token
	confirm["confirmation"] = q["namespace"].(string) + "/" + q["name"].(string)
	return confirm
}

func checkWorkloadWrites(t *testing.T, c engineClient, p obj) {
	t.Helper()
	for _, resource := range []string{"deployments", "statefulsets", "daemonsets"} {
		list := obj{"profile": p, "resource": resource, "namespace": "default"}
		rows := c.read(t, "catalog", list, "").Items
		if len(rows) == 0 {
			t.Fatal("missing sample in", resource)
		}
		row := rows[0]
		base := objectRequest(p, resource, row.Namespace, row.Name, row.UID)
		actions := []string{"apply", "restart", "delete"}
		if resource != "daemonsets" {
			actions = []string{"apply", "scale", "restart", "delete"}
		}
		for _, action := range actions {
			before := c.change(t, "editDocument", base, "loaded", "")
			if before.ResourceVersion == "" || !strings.Contains(before.Before, row.Name) {
				t.Fatal("missing workload identity")
			}
			change := maps.Clone(base)
			change["action"], change["resourceVersion"] = action, before.ResourceVersion
			marker := ""
			switch action {
			case "apply":
				marker = "registry.example.invalid/updated/"
				change["yaml"] = strings.Replace(before.Before, "registry.example.invalid/team/", marker, 1)
			case "scale":
				marker = "replicas: 6"
				change["replicas"] = 6
			}
			confirm := c.preview(t, change)
			still := c.change(t, "editDocument", base, "loaded", "")
			if still.ResourceVersion != before.ResourceVersion || still.Before != before.Before {
				t.Fatal("dry run unexpectedly persisted", resource, action)
			}
			c.change(t, "commitMutation", confirm, "committed", "")
			if action == "delete" {
				for _, left := range c.read(t, "catalog", list, "").Items {
					if left.UID == row.UID {
						t.Fatal("deleted object still visible", resource)
					}
				}
			} else {
				after := c.change(t, "editDocument", base, "loaded", "")
				if after.ResourceVersion == still.ResourceVersion || !strings.Contains(after.Before, marker) {
					t.Fatal("change missing after commit", resource, action)
				}
				if action == "restart" {
					c.change(t, "checkMutation", confirm, "verified", "")
				}
			}
		}
		t.Log(resource, "verified dry runs, committed changes and deletion")
	}
}

func TestEngineWorkloads(t *testing.T) {
	bin := os.Getenv("KH_ENGINE")
	if bin == "" {
		t.Skip("set KH_ENGINE for synthetic workload tests")
	}
	l, err := setup(t.TempDir(), 20, io.Discard)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(l.close)
	c := startEngine(t, bin, l)
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	tunnel := l.tunnelProfile("write-ssh")
	direct := obj{"id": "write-direct", "file": l.files.Kubeconfig, "context": "direct-lab"}
	for _, p := range []obj{tunnel, direct} {
		c.subscribe(t, ctx, p).wait(t, "online", 8*time.Second)
		checkWorkloadWrites(t, c, p)
	}
	if l.workloads.previews.Load() != 22 || l.workloads.commits.Load() != 22 {
		t.Fatalf("expected one dry run and one write per edit, got %d and %d", l.workloads.previews.Load(), l.workloads.commits.Load())
	}
}

func TestEngineWriteFailures(t *testing.T) {
	bin := os.Getenv("KH_ENGINE")
	if bin == "" {
		t.Skip("set KH_ENGINE for failure tests")
	}
	l, err := setup(t.TempDir(), 20, io.Discard)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(l.close)
	c := startEngine(t, bin, l)
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	p := l.tunnelProfile("failures")
	c.subscribe(t, ctx, p).wait(t, "online", 8*time.Second)
	for _, probe := range []struct{ resource, namespace, name, action, stage string }{
		{"deployments", "system", "ingress", "delete", "protected"},
		{"statefulsets", "platform", "registry", "restart", "config"},
	} {
		rows := c.read(t, "catalog", obj{"profile": p, "resource": probe.resource, "namespace": probe.namespace}, "").Items
		found := false
		for _, row := range rows {
			if row.Name != probe.name {
				continue
			}
			blocked := objectRequest(p, probe.resource, row.Namespace, row.Name, row.UID)
			blocked["action"] = probe.action
			c.change(t, "previewMutation", blocked, "error", probe.stage)
			found = true
		}
		if !found {
			t.Fatal("missing protection fixture", probe.name)
		}
	}
	if l.workloads.previews.Load() != 0 {
		t.Fatal("blocked operation reached workload API")
	}
	row := c.read(t, "catalog", obj{"profile": p, "resource": "deployments", "namespace": "default"}, "").Items[0]
	base := objectRequest(p, "deployments", row.Namespace, row.Name, row.UID)
	q := maps.Clone(base)
	q["action"], q["replicas"] = "scale", 7
	l.setMode(t, "document-unauthorized")
	c.change(t, "previewMutation", q, "error", "auth")
	l.setMode(t, "document-forbidden")
	if !c.change(t, "previewMutation", q, "error", "rbac").ReadDenied {
		t.Fatal("editor did not learn that target read access was revoked")
	}
	l.setMode(t, "write-forbidden")
	if c.change(t, "previewMutation", q, "error", "rbac").ReadDenied {
		t.Fatal("patch denial incorrectly invalidated readable YAML")
	}
	l.setMode(t, "normal")
	for _, tc := range []struct{ mode, stage string }{
		{"write-forbidden", "rbac"}, {"write-conflict", "stale"}, {"write-missing", "stale"}, {"write-stale", "stale"},
	} {
		confirm := c.preview(t, q)
		commits := l.workloads.commits.Load()
		l.setMode(t, tc.mode)
		c.change(t, "commitMutation", confirm, "error", tc.stage)
		l.setMode(t, "normal")
		want := int64(1)
		if tc.mode == "write-stale" {
			want = 0
		}
		if l.workloads.commits.Load()-commits != want {
			t.Fatal("unexpected commit attempts", tc.mode)
		}
	}
	first, second := c.preview(t, q), c.preview(t, q)
	c.change(t, "commitMutation", first, "committed", "")
	commits := l.workloads.commits.Load()
	c.change(t, "commitMutation", second, "error", "stale")
	c.change(t, "commitMutation", first, "error", "*")
	if l.workloads.commits.Load() != commits {
		t.Fatal("stale or spent token sent another write")
	}
	for _, action := range []string{"scale", "apply", "restart", "delete"} {
		change := maps.Clone(base)
		change["action"] = action
		switch action {
		case "scale":
			change["replicas"] = 8
		case "apply":
			current := c.change(t, "editDocument", base, "loaded", "")
			change["yaml"] = strings.Replace(current.Before, "registry.example.invalid/team/", "registry.example.invalid/unknown/", 1)
		}
		confirm := c.preview(t, change)
		l.setMode(t, "write-unknown")
		c.change(t, "commitMutation", confirm, "ambiguous", "ambiguous")
		if action != "delete" {
			l.setMode(t, "document-forbidden")
			if !c.change(t, "checkMutation", confirm, "unverified", "rbac").ReadDenied {
				t.Fatal("readback denial lost")
			}
		}
		l.setMode(t, "normal")
		c.change(t, "checkMutation", confirm, "verified", "")
		c.change(t, "commitMutation", confirm, "error", "stale")
		commits++
		if l.workloads.commits.Load() != commits {
			t.Fatal("uncertain write was replayed", action)
		}
	}
}

func TestAtomicWorkloadVersion(t *testing.T) {
	l, err := setup(t.TempDir(), 20, io.Discard)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(l.close)
	r := catalogKinds[0]
	out := make(chan int, 2)
	for n := 2; n <= 3; n++ {
		go func() {
			change := obj{
				"metadata": obj{"resourceVersion": "100", "uid": "tunnel-deployments-api-gateway"},
				"spec":     obj{"replicas": float64(n)},
			}
			_, code := l.applyLabChange("tunnel", r, 0, change, false, false, false)
			out <- code
		}()
	}
	a, b := <-out, <-out
	if min(a, b) != 200 || max(a, b) != 409 {
		t.Fatal("expected one conditional write and one conflict", a, b)
	}
	if l.currentSample("direct", r, 0)["metadata"].(obj)["resourceVersion"] != "100" {
		t.Fatal("mutation escaped cluster boundary")
	}
}

// Simulate deletion just after the engine's last GET. An apply request can
// normally create an object; an old UID and resourceVersion must prevent this
// and must also protect a newly created, same-name workload.
func checkApplyRace(t *testing.T, request func(string, string, string) (int, string)) {
	t.Helper()
	const path = "/apis/apps/v1/namespaces/default/deployments/workload-race"
	const patch = path + "?fieldManager=macubernetes&fieldValidation=Strict"
	samples := lab{start: time.Now().UTC()}
	item := samples.sampleResource("race", catalogKinds[0], 0)
	delete(item, "status")
	meta := obj{"name": "workload-race", "namespace": "default"}
	item["metadata"] = meta
	body, _ := json.Marshal(item)
	create := func() obj {
		t.Helper()
		code, raw := request("APPLY", patch, string(body))
		var created obj
		if code != 201 || json.Unmarshal([]byte(raw), &created) != nil {
			t.Fatal("unable to create isolated race sample", code)
		}
		return created["metadata"].(obj)
	}
	original := create()
	meta["uid"], meta["resourceVersion"] = original["uid"], original["resourceVersion"]
	item["spec"].(obj)["replicas"] = 7
	stale, _ := json.Marshal(item)
	if code, _ := request("DELETE", path, `{"propagationPolicy":"Background"}`); code != 200 && code != 202 {
		t.Fatal("unable to delete isolated race sample", code)
	}
	if code, _ := request("GET", path, ""); code != 404 {
		t.Fatal("test deletion did not complete", code)
	}
	verifyRejected := func() {
		t.Helper()
		code, _ := request("APPLY", patch, string(stale))
		t.Logf("Apply with stale UID + resourceVersion: HTTP %d", code)
		if code != 409 && code != 422 && code != 404 {
			t.Fatal("stale apply unexpectedly accepted or indeterminate", code)
		}
	}
	verifyRejected()
	if code, _ := request("GET", path, ""); code != 404 {
		t.Fatal("stale Apply re-created deleted workload", code)
	}
	replacement := create()
	verifyRejected()
	code, raw := request("GET", path, "")
	var current obj
	if code != 200 || json.Unmarshal([]byte(raw), &current) != nil || current["metadata"].(obj)["resourceVersion"] != replacement["resourceVersion"] || current["metadata"].(obj)["uid"] == original["uid"] {
		t.Fatal("stale Apply affected a replacement workload")
	}
	if code, _ := request("DELETE", path, `{"propagationPolicy":"Background"}`); code != 200 && code != 202 {
		t.Fatal("unable to remove race sample", code)
	}
}
