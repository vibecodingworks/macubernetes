package main

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"testing"
	"time"
)

// Keep a small transport-independent smoke test available without KH_ENGINE.
func TestLogParameters(t *testing.T) {
	l, err := setup(t.TempDir(), 20, io.Discard)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(l.close)
	for _, tc := range []struct {
		query       string
		code, bytes int
	}{
		{"?container=proxy&tailLines=0", 200, 0},
		{"?container=proxy&limitBytes=19", 200, 19},
		{"?container=missing", 400, -1},
		{"?tailLines=-1", 400, -1},
		{"?limitBytes=xyz", 400, -1},
	} {
		path := "/api/v1/namespaces/default/pods/" + podName("direct", 0) + "/log" + tc.query
		r := httptest.NewRequest(http.MethodGet, path, nil)
		r.Header.Set("Authorization", "Bearer synthetic-lab-token")
		w := httptest.NewRecorder()
		l.api("direct", w, r)
		if w.Code != tc.code || tc.bytes >= 0 && w.Body.Len() != tc.bytes {
			t.Fatalf("%s: status %d, bytes %d", tc.query, w.Code, w.Body.Len())
		}
	}
}

type catalogRow struct {
	UID, Name, Namespace, Status, Ready, Detail string
	Created                                     int64
}
type readReply struct {
	Items              []catalogRow
	Text, Stage, Error string
	Truncated          bool
	ResumeOnReconnect  bool
}

func (c engineClient) read(t *testing.T, command string, q obj, want string) readReply {
	t.Helper()
	raw := c.call(t, command, q, 12*time.Second)
	var reply readReply
	if err := json.Unmarshal([]byte(raw), &reply); err != nil {
		t.Fatal(command, err)
	}
	if reply.Stage != want || (reply.Error == "") != (want == "") {
		t.Fatalf("%s %v: want %q, got %q (%s)", command, q["resource"], want, reply.Stage, reply.Error)
	}
	if want != "" && (reply.Text != "" || len(reply.Items) != 0) {
		t.Fatal("failed request exposed stale content")
	}
	return reply
}

func objectRequest(p obj, resource, ns, name, uid string) obj {
	return obj{"profile": p, "resource": resource, "namespace": ns, "name": name, "uid": uid}
}

func (c engineClient) checkDocument(t *testing.T, profile obj, resource, kind, ns, name, uid string) {
	t.Helper()
	q := objectRequest(profile, resource, ns, name, uid)
	doc := c.read(t, "document", q, "")
	if doc.Truncated || !strings.Contains(doc.Text, name) || !strings.Contains(doc.Text, kind) || !strings.Contains(doc.Text, ns) {
		t.Fatalf("missing %s identity in document for %s/%s", kind, ns, name)
	}
	q["uid"] = "replaced-" + uid
	c.read(t, "document", q, "stale")
}

func checkCatalog(t *testing.T, c engineClient, p obj, id string) {
	t.Helper()
	for _, r := range catalogKinds {
		q := obj{"profile": p, "resource": r.resource}
		all := c.read(t, "catalog", q, "").Items
		if len(all) != len(r.apps) {
			t.Fatalf("%s: got %d items, want %d", r.resource, len(all), len(r.apps))
		}
		for _, row := range all {
			if row.Created <= 0 || row.Status == "" || row.Detail == "" || row.Ready == "" || row.Namespace == "" || !strings.HasPrefix(row.UID, id+"-") {
				t.Fatalf("missing or mixed %s data: %+v", r.resource, row)
			}
		}
		q["namespace"] = "platform"
		scoped := c.read(t, "catalog", q, "").Items
		if len(scoped) == 0 || len(scoped) >= len(all) {
			t.Fatalf("missing namespace filter for %s", r.kind)
		}
		for _, row := range scoped {
			if row.Namespace != "platform" {
				t.Fatal("cross-namespace result")
			}
		}
		first := scoped[0]
		c.checkDocument(t, p, r.resource, r.kind, first.Namespace, first.Name, first.UID)
		q["namespace"] = "sandbox"
		rows := c.read(t, "catalog", q, "").Items
		if rows == nil || len(rows) > 0 {
			t.Fatalf("expected empty list for %s in sandbox", r.kind)
		}
	}
}

func checkLogs(t *testing.T, c engineClient, p obj, id string, rows []pod) obj {
	t.Helper()
	var sample pod
	for _, row := range rows {
		if row.Name == podName(id, 0) {
			sample = row
		}
	}
	if sample.UID == "" || len(sample.Containers) != 2 || sample.Ready != "2/2" {
		t.Fatalf("missing two-container pod %s", podName(id, 0))
	}
	c.checkDocument(t, p, "pods", "Pod", sample.Namespace, sample.Name, sample.UID)
	q := objectRequest(p, "pods", sample.Namespace, sample.Name, sample.UID)
	doc := c.read(t, "document", q, "")
	if !strings.Contains(doc.Text, "synthetic-value-canary") || strings.Contains(doc.Text, "[REDACTED]") {
		t.Fatal("Pod YAML did not retain the environment value from the API")
	}
	q["container"] = "api-gateway"
	full := c.read(t, "podLogs", q, "")
	if strings.Contains(full.Text, "synthetic-log-canary") || !strings.Contains(full.Text, "[REDACTED]") || !strings.Contains(full.Text, "GET /readyz") {
		t.Fatal("expected a masked log line and readable non-sensitive lines")
	}
	q["tail"] = 2
	for _, container := range []string{"api-gateway", "proxy"} {
		for _, previous := range []bool{false, true} {
			q["container"], q["previous"] = container, previous
			text := c.read(t, "podLogs", q, "")
			want := "current"
			if previous {
				want = "previous"
			}
			if text.Truncated || strings.Count(text.Text, "/"+container+" "+want) != 2 || strings.Contains(text.Text, "shutdown complete") != previous {
				t.Fatalf("incorrect log selection (%s, %s): %q", container, want, text.Text)
			}
		}
	}
	q["uid"] = "old-" + sample.UID
	c.read(t, "podLogs", q, "stale")
	q["uid"] = sample.UID
	q["container"] = "missing"
	c.read(t, "podLogs", q, "config")
	q["container"] = "api-gateway"
	q["tail"] = 0
	c.read(t, "podLogs", q, "config")
	q["tail"] = 2
	q["previous"] = false
	for _, row := range rows {
		if row.Name == podName(id, 1) {
			noHistory := objectRequest(p, "pods", row.Namespace, row.Name, row.UID)
			noHistory["previous"], noHistory["container"] = true, row.Containers[0]
			c.read(t, "podLogs", noHistory, "api")
		}
	}
	return q
}

func TestEngineCatalog(t *testing.T) {
	bin := os.Getenv("KH_ENGINE")
	if bin == "" {
		t.Skip("set KH_ENGINE for catalog, document and log integration tests")
	}
	l, err := setup(t.TempDir(), 20, io.Discard)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(l.close)
	c := startEngine(t, bin, l)
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	tunnel := l.tunnelProfile("catalog-alpha")
	direct := obj{"id": "catalog-beta", "file": l.files.Kubeconfig, "context": "direct-lab"}
	query := obj{"profile": tunnel, "resource": "deployments"}
	c.read(t, "catalog", query, "session")
	a := c.subscribe(t, ctx, tunnel)
	b := c.subscribe(t, ctx, direct)
	before := a.wait(t, "online", 8*time.Second)
	second := b.wait(t, "online", 8*time.Second)
	checkCatalog(t, c, tunnel, "tunnel")
	checkCatalog(t, c, direct, "direct")
	logs := checkLogs(t, c, tunnel, "tunnel", before.Pods)
	directLog := checkLogs(t, c, direct, "direct", second.Pods)
	t.Log("direct + SSH: 9 catalogs, namespace filters, object GET, stale UID, multi-container and previous logs")
	l.setMode(t, "catalog-forbidden")
	c.read(t, "catalog", query, "rbac")
	c.read(t, "podLogs", logs, "")
	l.setMode(t, "document-forbidden")
	c.read(t, "document", logs, "rbac")
	l.setMode(t, "logs-forbidden")
	c.read(t, "podLogs", logs, "rbac")
	c.read(t, "podLogs", directLog, "")
	l.setMode(t, "replaced-during-log")
	c.read(t, "podLogs", logs, "stale")
	l.setMode(t, "large-log")
	large := c.read(t, "podLogs", logs, "")
	if !large.Truncated || len(large.Text) == 0 || len(large.Text) > 1<<20 {
		t.Fatalf("log limit not reported: truncated=%t len=%d", large.Truncated, len(large.Text))
	}
	l.setMode(t, "normal")
	c.read(t, "podLogs", logs, "")
	l.waitSessions(t, 1)
	tunnel["namespace"] = "default"
	c.subscribe(t, ctx, tunnel).wait(t, "online", 8*time.Second)
	scoped := c.read(t, "catalog", query, "").Items
	if len(scoped) == 0 {
		t.Fatal("no items in scoped default namespace")
	}
	for _, row := range scoped {
		if row.Namespace != "default" {
			t.Fatal("profile scope leaked")
		}
	}
	query["namespace"] = "platform"
	c.read(t, "catalog", query, "config")
	query["resource"] = "secrets"
	query["namespace"] = "default"
	c.read(t, "catalog", query, "config")
	cancel()
	l.waitSessions(t, 0)
	t.Log("confirmed denial isolation, Pod replacement during log read, profile scope, resource allow list")
}

// Populate only the disposable loopback kube-apiserver. Strip fields assigned
// by the real API and let its allocator select a Service IP in its own CIDR.
func checkRealCatalog(t *testing.T, c engineClient, p obj, id string, request func(string, string, string) (int, string)) {
	t.Helper()
	l := lab{start: time.Now().UTC()}
	for _, r := range catalogKinds {
		item := l.sampleResource(id, r, r.apps[0])
		delete(item, "status")
		meta := item["metadata"].(obj)
		for _, k := range []string{"resourceVersion", "creationTimestamp", "uid"} {
			delete(meta, k)
		}
		if r.kind == "Service" {
			delete(item["spec"].(obj), "clusterIP")
		}
		data, err := json.Marshal(item)
		if err != nil {
			t.Fatal(err)
		}
		path := fmt.Sprintf("%s/namespaces/default/%s", apiBase(r.version), r.resource)
		method := "POST"
		if r.mutable() {
			// Use the same manager and operation to provision editable
			// fields. A normal POST would acquire separate field ownership.
			method = "APPLY"
			path += "/" + meta["name"].(string) + "?fieldManager=macubernetes"
		}
		if code, out := request(method, path, string(data)); code != 201 {
			t.Fatalf("create %s: %d %s", r.kind, code, out)
		}
		found := false
		for _, row := range c.read(t, "catalog", obj{"profile": p, "resource": r.resource}, "").Items {
			if row.Name != meta["name"] {
				continue
			}
			if row.UID == "" || row.Namespace != "default" {
				t.Fatalf("missing real identity for %s", r.kind)
			}
			c.checkDocument(t, p, r.resource, r.kind, row.Namespace, row.Name, row.UID)
			found = true
		}
		if !found {
			t.Fatal("new object missing from", r.resource)
		}
	}
	t.Log("verified all 9 namespaced resource lists, individual documents and UID mismatches on real control plane")
}
