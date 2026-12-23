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

func checkPlatformDocument(t *testing.T, c engineClient, p obj, r catalogKind, row catalogRow) {
	t.Helper()
	c.checkDocument(t, p, r.resource, r.kind, row.Namespace, row.Name, row.UID)
	if r.kind == "ConfigMap" {
		req := objectRequest(p, r.resource, row.Namespace, row.Name, row.UID)
		text := c.read(t, "document", req, "").Text
		for _, marker := range []string{configCanary, binaryCanary, annotationCanary} {
			if !strings.Contains(text, marker) || strings.Contains(row.Detail, marker) {
				t.Fatal("ConfigMap object value must be available in YAML only")
			}
		}
		if strings.Contains(text, "[REDACTED]") || !strings.Contains(row.Detail, "sample.bin") || row.Ready != "4" {
			t.Fatal("expected complete ConfigMap YAML alongside a key-only list row")
		}
	}
}

func TestEnginePlatform(t *testing.T) {
	bin := os.Getenv("KH_ENGINE")
	if bin == "" {
		t.Skip("set KH_ENGINE for M2 catalog tests")
	}
	l, err := setup(t.TempDir(), 20, io.Discard)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(l.close)
	c := startEngine(t, bin, l)
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	tunnel := l.tunnelProfile("platform-ssh")
	direct := obj{"id": "platform-direct", "file": l.files.Kubeconfig, "context": "direct-lab"}
	for _, p := range []obj{tunnel, direct} {
		c.subscribe(t, ctx, p).wait(t, "online", 8*time.Second)
		for _, r := range platformKinds {
			q := obj{"profile": p, "resource": r.commandName()}
			rows := c.read(t, "catalog", q, "").Items
			want := len(r.apps)
			if r.kind == "PodMetrics" {
				want = l.n
			}
			if len(rows) != want {
				t.Fatalf("%s: got %d rows, expected %d", r.kind, len(rows), want)
			}
			for _, row := range rows {
				if row.UID == "" || row.Name == "" || row.Created <= 0 || row.Detail == "" || row.Ready == "" || row.Status == "" || r.clusterScoped() != (row.Namespace == "") {
					t.Fatalf("invalid %s row %+v", r.kind, row)
				}
			}
			if r.kind == "PodMetrics" {
				first := rows[0]
				if !strings.HasPrefix(first.Name, "api-gateway-") || first.Status != "75m" || first.Ready != "96 MiB" {
					t.Fatalf("incorrect CPU and memory sum for both containers: %+v", first)
				}
				c.read(t, "document", objectRequest(p, r.commandName(), first.Namespace, first.Name, first.UID), "config")
			} else {
				checkPlatformDocument(t, c, p, r, rows[0])
			}
			q["namespace"] = "platform"
			if r.clusterScoped() {
				c.read(t, "catalog", q, "config")
				continue
			}
			scoped := c.read(t, "catalog", q, "").Items
			if len(scoped) == 0 || len(scoped) >= len(rows) {
				t.Fatal("incorrect scope for", r.kind)
			}
			for _, row := range scoped {
				if row.Namespace != "platform" {
					t.Fatal("namespace mismatch")
				}
			}
			q["namespace"] = "sandbox"
			if rows := c.read(t, "catalog", q, "").Items; rows == nil || len(rows) != 0 {
				t.Fatal("expected an empty sandbox")
			}
		}
		t.Log(p["context"], "verified ConfigMap YAML and key-only list rows, storage, RBAC, CRD definitions and multi-container metrics")
	}
	l.waitSessions(t, 1)
	for mode, stage := range map[string]string{"metrics-unavailable": "metrics", "metrics-forbidden": "rbac"} {
		l.setMode(t, mode)
		c.read(t, "catalog", obj{"profile": tunnel, "resource": "podmetrics"}, stage)
		c.read(t, "catalog", obj{"profile": tunnel, "resource": "configmaps"}, "")
		c.read(t, "catalog", obj{"profile": direct, "resource": "podmetrics"}, "")
	}
	l.setMode(t, "normal")
	tunnel["namespace"] = "default"
	c.subscribe(t, ctx, tunnel).wait(t, "online", 8*time.Second)
	c.read(t, "catalog", obj{"profile": tunnel, "resource": "clusterroles"}, "config")
	metrics := c.read(t, "catalog", obj{"profile": tunnel, "resource": "podmetrics"}, "").Items
	if len(metrics) != 8 {
		t.Fatal("fixed namespace metrics must list exactly the default Pods")
	}
	for _, row := range metrics {
		if row.Namespace != "default" {
			t.Fatal("fixed namespace metrics included another namespace")
		}
	}
	c.read(t, "catalog", obj{"profile": tunnel, "resource": "podmetrics", "namespace": "platform"}, "config")
	c.read(t, "catalog", obj{"profile": tunnel, "resource": "widgets"}, "config")
	cancel()
	l.waitSessions(t, 0)
}

// The control planes are per-test, isolated and unaffiliated with any user
// configuration. Subjects refer to a nonexistent synthetic service account.
func checkRealPlatform(t *testing.T, c engineClient, p obj, id string, request func(string, string, string) (int, string)) {
	t.Helper()
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	cluster := maps.Clone(p)
	cluster["id"], cluster["namespace"] = id+"-platform", ""
	c.subscribe(t, ctx, cluster).wait(t, "online", 8*time.Second)
	samples := lab{start: time.Now().UTC()}
	for _, r := range platformKinds {
		if r.kind == "PodMetrics" {
			// No metrics-server is deployed on these standalone API servers.
			c.read(t, "catalog", obj{"profile": cluster, "resource": "podmetrics"}, "metrics")
			continue
		}
		item := samples.platformResource(id, r, r.apps[0])
		delete(item, "status")
		meta := item["metadata"].(obj)
		for _, k := range []string{"resourceVersion", "creationTimestamp", "uid"} {
			delete(meta, k)
		}
		path := apiBase(r.version)
		if !r.clusterScoped() {
			path += "/namespaces/default"
		}
		body, err := json.Marshal(item)
		if err != nil {
			t.Fatal(err)
		}
		if code, out := request("POST", path+"/"+r.resource, string(body)); code != 201 {
			t.Fatalf("create %s: %d %s", r.kind, code, out)
		}
		rows := c.read(t, "catalog", obj{"profile": cluster, "resource": r.resource}, "").Items
		found := false
		for _, row := range rows {
			if row.Name == meta["name"] {
				checkPlatformDocument(t, c, cluster, r, row)
				found = true
				break
			}
		}
		if !found {
			t.Fatal("new object missing from", r.kind)
		}
	}
	t.Log("verified nine M2 catalog kinds and unavailable metrics on a standalone control plane")
}
