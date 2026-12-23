package main

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"strings"
	"testing"
	"time"
)

type resourceRow struct {
	Name, Status, IP, Version, Roles, OS string
	Created                              int64
}

func (c engineClient) resources(t *testing.T, profile obj, kind, wantStage string) map[string]resourceRow {
	t.Helper()
	raw := c.call(t, kind, profile, 7*time.Second)
	var res struct {
		Items        []resourceRow
		Error, Stage string
	}
	if err := json.Unmarshal([]byte(raw), &res); err != nil {
		t.Fatalf("%s decode: %v", kind, err)
	}
	if res.Stage != wantStage || (wantStage == "") != (res.Error == "") {
		t.Fatalf("%s: want stage %q, got %q (%s)", kind, wantStage, res.Stage, res.Error)
	}
	if wantStage != "" {
		if len(res.Items) != 0 {
			t.Fatalf("%s: failed lookup returned stale rows", kind)
		}
		if wantStage == "rbac" && !strings.Contains(strings.ToLower(res.Error), kind) {
			t.Fatalf("%s: unclear permission error %q", kind, res.Error)
		}
	}
	rows := make(map[string]resourceRow)
	for _, row := range res.Items {
		if row.Name == "" || row.Created <= 0 || row.Status == "" {
			t.Fatalf("%s: missing fields: %+v", kind, row)
		}
		if _, duplicate := rows[row.Name]; duplicate {
			t.Fatalf("%s: duplicate %s", kind, row.Name)
		}
		rows[row.Name] = row
	}
	return rows
}

func checkLabResources(t *testing.T, c engineClient, p obj, id string, pods []pod) {
	t.Helper()
	nodes := c.resources(t, p, "nodes", "")
	spaces := c.resources(t, p, "namespaces", "")
	if len(nodes) != 5 || len(spaces) != 4 {
		t.Fatalf("expected 5 nodes and 4 namespaces, got %d and %d", len(nodes), len(spaces))
	}
	for i := 1; i <= 5; i++ {
		name := fmt.Sprintf("%s-node-%02d", id, i)
		row := nodes[name]
		role, state := "worker", "Ready"
		if i == 1 {
			role = "control-plane"
		}
		if i == 5 {
			state = "Ready, SchedulingDisabled"
		}
		if row.Roles != role || row.Status != state || row.IP != fmt.Sprintf("%s.0.%d", networkPrefix(id), 10+i) || row.Version != "v1.34.2" || row.OS != "Ubuntu 24.04.3 LTS" {
			t.Fatalf("%s: invalid node: %+v", name, row)
		}
	}
	for _, name := range []string{"default", "platform", "system", "sandbox"} {
		row := spaces[name]
		if row.Status != "Active" || row.IP != "" || row.Version != "" || row.Roles != "" || row.OS != "" {
			t.Fatalf("%s: invalid namespace: %+v", name, row)
		}
	}
	for _, pod := range pods {
		if nodes[pod.Node].Name == "" || pod.Node == id+"-node-05" {
			t.Fatalf("%s: unexpected node %s", pod.Name, pod.Node)
		}
		if spaces[pod.Namespace].Name == "" || pod.Namespace == "sandbox" {
			t.Fatalf("%s: unexpected namespace %s", pod.Name, pod.Namespace)
		}
	}
}

func TestEngineResources(t *testing.T) {
	path := os.Getenv("KH_ENGINE")
	if path == "" {
		t.Skip("set KH_ENGINE to verify active-session resource requests")
	}
	l, err := setup(t.TempDir(), 20, io.Discard)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(l.close)
	c := startEngine(t, path, l)
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	tunnel := l.tunnelProfile("resource-ssh")
	direct := obj{"id": "resource-direct", "file": l.files.Kubeconfig, "context": "direct-lab"}
	c.resources(t, tunnel, "nodes", "session")
	a := c.subscribe(t, ctx, tunnel)
	b := c.subscribe(t, ctx, direct)
	first := a.wait(t, "online", 8*time.Second)
	other := b.wait(t, "online", 8*time.Second)
	restart := verifySnapshot(t, first, "10.32.")
	verifySnapshot(t, other, "10.54.")
	checkLabResources(t, c, tunnel, "tunnel", first.Pods)
	checkLabResources(t, c, direct, "direct", other.Pods)
	l.waitSessions(t, 1)
	// Same ID with a different profile must never borrow the current live tunnel.
	stale := l.tunnelProfile("resource-ssh")
	stale["namespace"] = "platform"
	c.resources(t, stale, "namespaces", "session")

	l.setMode(t, "nodes-forbidden")
	c.resources(t, tunnel, "nodes", "rbac")
	if len(c.resources(t, tunnel, "namespaces", "")) != 4 {
		t.Fatal("node denial also blocked namespaces")
	}
	if len(c.resources(t, direct, "nodes", "")) != 5 {
		t.Fatal("node denial affected direct cluster")
	}
	// Read the very next event, so a reconnect cannot hide a lost WATCH.
	select {
	case e := <-a:
		if e.err != nil || e.State != "online" || verifySnapshot(t, e, "10.32.") == restart {
			t.Fatalf("WATCH interrupted by nodes denial: %s %s (%v)", e.State, e.Stage, e.err)
		}
	case <-time.After(8 * time.Second):
		t.Fatal("no WATCH while access to nodes was denied")
	}
	l.setMode(t, "namespaces-forbidden")
	c.resources(t, tunnel, "namespaces", "rbac")
	if len(c.resources(t, tunnel, "nodes", "")) != 5 {
		t.Fatal("namespace denial also blocked nodes")
	}
	if len(c.resources(t, direct, "namespaces", "")) != 4 {
		t.Fatal("namespace denial affected direct cluster")
	}
	l.setMode(t, "normal")
	checkLabResources(t, c, tunnel, "tunnel", first.Pods)
	l.waitSessions(t, 1)
	// A namespace with no Pods must still expose all cluster-level resources.
	tunnel["namespace"] = "sandbox"
	empty := c.subscribe(t, ctx, tunnel).wait(t, "online", 8*time.Second)
	if len(empty.Pods) != 0 {
		t.Fatal("expected an empty sandbox")
	}
	checkLabResources(t, c, tunnel, "tunnel", empty.Pods)
	cancel()
	l.waitSessions(t, 0)
	t.Log("verified 5 nodes, 4 namespaces, empty worker and sandbox, independent RBAC failures and live Pod WATCH")
}
