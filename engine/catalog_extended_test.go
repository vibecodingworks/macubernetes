package main

import (
	"encoding/json"
	"fmt"
	"net/http"
	"strings"
	"sync/atomic"
	"testing"
)

// Exercise public RPC paths against an isolated HTTPS API, including a
// scope-limited profile. No access to kubeconfig or a real cluster is needed.
func TestPlatformCatalog(t *testing.T) {
	const rbac = "/apis/rbac.authorization.k8s.io/v1"
	cases := []struct {
		resource, endpoint, kind, name, body, status, ready, detail string
		cluster                                                     bool
	}{
		{"configmaps", "/api/v1/namespaces/development/configmaps", "ConfigMap", "settings",
			`"data":{"app.conf":"hidden-value"},"binaryData":{"blob":"aGlkZGVuLXZhbHVl"},"immutable":true,"unexpected":"hidden-value"`,
			"Immutable", "2", "app.conf, blob", false},
		{"persistentvolumeclaims", "/api/v1/namespaces/development/persistentvolumeclaims", "PersistentVolumeClaim", "cache",
			`"spec":{"storageClassName":"ssd","resources":{"requests":{"storage":"4Gi"}},"accessModes":["ReadWriteOnce"],"volumeName":"pv-1"},"status":{"phase":"Bound","capacity":{"storage":"8Gi"}}`,
			"Bound", "8Gi", "ssd · ReadWriteOnce · pv-1", false},
		{"persistentvolumes", "/api/v1/persistentvolumes", "PersistentVolume", "pv-1",
			`"spec":{"storageClassName":"ssd","mountOptions":["hidden-value"],"csi":{"volumeAttributes":{"test":"hidden-value"}},"capacity":{"storage":"8Gi"},"claimRef":{"namespace":"ns","name":"cache"}},"status":{"phase":"Bound"}`,
			"Bound", "8Gi", "ssd · ns/cache", true},
		{"storageclasses", "/apis/storage.k8s.io/v1/storageclasses", "StorageClass", "ssd",
			`"provisioner":"store.example","parameters":{"backend":"hidden-value"},"volumeBindingMode":"WaitForFirstConsumer"`,
			"Delete", "WaitForFirstConsumer", "store.example", true},
		{"roles", rbac + "/namespaces/development/roles", "Role", "reader",
			`"rules":[{"verbs":["list","get"],"resources":["pods"]}]`, "1", "get, list", "pods", false},
		{"rolebindings", rbac + "/namespaces/development/rolebindings", "RoleBinding", "binding",
			`"roleRef":{"kind":"Role","name":"reader"},"subjects":[{"kind":"User"}]`, "Role", "1", "reader", false},
		{"clusterroles", rbac + "/clusterroles", "ClusterRole", "system:observer",
			`"rules":[{"verbs":["get"],"resources":["pods"]},{"verbs":["get"],"resources":["services"]}]`,
			"2", "get", "pods, services", true},
		{"clusterrolebindings", rbac + "/clusterrolebindings", "ClusterRoleBinding", "system:link",
			`"roleRef":{"kind":"ClusterRole","name":"system:observer"},"subjects":[{},{}]`, "ClusterRole", "2", "system:observer", true},
		{"customresourcedefinitions", "/apis/apiextensions.k8s.io/v1/customresourcedefinitions", "CustomResourceDefinition", "tasks.example.org",
			`"spec":{"names":{"kind":"Task"},"group":"example.org","scope":"Namespaced","versions":[{"name":"v1","served":true,"schema":{"example":"hidden-value"}},{"name":"v0","served":false}],"conversion":{"clientConfig":{"caBundle":"hidden-value"}}},"status":{"conditions":[{"type":"Established","status":"True"}]}`,
			"Established", "Namespaced", "Task · example.org · v1", true},
	}
	for _, tc := range cases {
		t.Run(tc.resource, func(t *testing.T) {
			ns := "development"
			if tc.cluster {
				ns = ""
			}
			obj := fmt.Sprintf(`{"kind":%q,"metadata":{"name":%q,"namespace":%q,"uid":"u","annotations":{"example":"hidden-value","kubectl.kubernetes.io/last-applied-configuration":"hidden-value"}},%s}`, tc.kind, tc.name, ns, tc.body)
			var deny atomic.Bool
			s, p, _ := resourceFixture(t, func(w http.ResponseWriter, r *http.Request) {
				if r.Method != "GET" {
					t.Errorf("unexpected verb %s", r.Method)
					http.Error(w, "", 400)
					return
				}
				if deny.Load() {
					http.Error(w, "hidden-value", 403)
					return
				}
				switch r.URL.Path {
				case "/prefix" + tc.endpoint:
					fmt.Fprintf(w, `{"kind":"%sList","items":[%s]}`, tc.kind, obj)
				case "/prefix" + tc.endpoint + "/" + tc.name:
					fmt.Fprint(w, obj)
				default:
					t.Errorf("unexpected path %s", r.URL.Path)
					http.NotFound(w, r)
				}
			})
			p.Namespace = ns
			s.active[p.ID].live.profile = p
			q := readQuery{Profile: p, Resource: tc.resource}
			var out catalogResult
			readRPC(t, s, "catalog", q, &out)
			if out.Error != "" || len(out.Items) != 1 {
				t.Fatalf("catalog: %+v", out)
			}
			row := out.Items[0]
			if row.Status != tc.status || row.Ready != tc.ready || row.Detail != tc.detail || row.Namespace != ns {
				t.Fatalf("fields: %+v", row)
			}
			q.UID, q.Name = row.UID, row.Name
			var doc textResult
			readRPC(t, s, "document", q, &doc)
			if doc.Error != "" || !strings.Contains(doc.Text, tc.name) || strings.Contains(doc.Text, "hidden-value") || strings.Contains(doc.Text, "aGlkZGVuLXZhbHVl") || strings.Contains(doc.Text, "last-applied") {
				t.Fatal("unsafe or invalid preview")
			}
			if tc.resource == "configmaps" && (!strings.Contains(doc.Text, "app.conf") || !strings.Contains(doc.Text, "blob") || strings.Count(doc.Text, redacted) != 3) {
				t.Fatal("expected only masked data, binaryData, and annotation keys")
			}
			deny.Store(true)
			readRPC(t, s, "catalog", q, &out)
			readRPC(t, s, "document", q, &doc)
			if out.Stage != "rbac" || doc.Stage != "rbac" || len(out.Items) != 0 || doc.Text != "" || strings.Contains(out.Error+doc.Error, "hidden-value") {
				t.Fatal("list or get denial leaked data")
			}
		})
	}
}

func TestPlatformScope(t *testing.T) {
	var calls atomic.Int32
	s, p, _ := resourceFixture(t, func(w http.ResponseWriter, r *http.Request) { calls.Add(1); http.NotFound(w, r) })
	for _, resource := range []string{"clusterroles", "clusterrolebindings", "persistentvolumes", "storageclasses", "example.org/tasks", "secrets", "podmetrics/../../pods"} {
		q := readQuery{Profile: p, Resource: resource, UID: "ok", Name: "ok"}
		if s.catalog(t.Context(), q).Stage != "config" || s.readText(t.Context(), q, false).Stage != "config" {
			t.Fatalf("invalid scope accepted for %s", resource)
		}
	}
	definition := readQuery{Profile: p, Resource: "customresourcedefinitions", Namespace: "development", Name: "tasks.example.org", UID: "ok"}
	if s.catalog(t.Context(), definition).Stage != "config" || s.readText(t.Context(), definition, false).Stage != "config" {
		t.Fatal("explicit namespace cannot list CRD API metadata or display CRD YAML")
	}
	for _, name := range []string{".", "..", "../secret", "a?watch=true", "x%2Fstatus", "test#x", "../../", "test\\path"} {
		q := readQuery{Profile: p, Resource: "roles", UID: "ok", Name: name}
		if s.readText(t.Context(), q, false).Stage != "config" {
			t.Errorf("invalid RBAC name %q accepted", name)
		}
	}
	if attempts := calls.Load(); attempts != 0 {
		t.Fatalf("%d invalid requests reached transport", attempts)
	}
}

func TestPodMetrics(t *testing.T) {
	var code atomic.Int32
	s, p, _ := resourceFixture(t, func(w http.ResponseWriter, r *http.Request) {
		if r.Method != "GET" || r.URL.Path != "/prefix/apis/metrics.k8s.io/v1beta1/namespaces/development/pods" {
			t.Errorf("unexpected metrics path %s", r.URL.Path)
		}
		if c := int(code.Load()); c != 0 {
			http.Error(w, "hidden-value", c)
			return
		}
		fmt.Fprint(w, `{"kind":"PodMetricsList","items":[{"metadata":{"name":"a","namespace":"development"},"timestamp":"2025-01-01T00:00:00Z","window":"30s","containers":[{"usage":{"cpu":"12345678n","memory":"65536Ki"}},{"usage":{"cpu":"1m","memory":"32Mi"}}]}]}`)
	})
	q := readQuery{Profile: p, Resource: "podmetrics"}
	var out catalogResult
	readRPC(t, s, "catalog", q, &out)
	if len(out.Items) != 1 || out.Items[0].Status != "13.3m" || out.Items[0].Ready != "96 MiB" || out.Items[0].Created != 1735689600 || out.Items[0].UID != "development/a" {
		t.Fatalf("metrics %+v", out)
	}
	row := out.Items[0]
	if row.CPUMillis == nil || *row.CPUMillis <= 13.34567 || *row.CPUMillis >= 13.34569 ||
		row.MemoryMiB == nil || *row.MemoryMiB != 96 {
		t.Fatal("metrics omitted or rounded numeric usage for sorting")
	}
	if s.readText(t.Context(), q, false).Stage != "config" {
		t.Fatal("allowed metrics document")
	}
	for c, stage := range map[int]string{401: "auth", 403: "rbac", 404: "metrics", 503: "metrics"} {
		code.Store(int32(c))
		readRPC(t, s, "catalog", q, &out)
		if out.Stage != stage || len(out.Items) != 0 || strings.Contains(out.Error, "hidden-value") {
			t.Errorf("unexpected %d response %+v", c, out)
		}
	}
	var partial catalogObject
	if json.Unmarshal([]byte(`{"containers":[{"usage":{"cpu":"1","memory":"16Mi"}},{"usage":{"cpu":"garbage"}}]}`), &partial) != nil {
		t.Fatal("decode")
	}
	row = partial.item("podmetrics")
	if row.Ready != "" || row.Status != "" || row.CPUMillis != nil || row.MemoryMiB != nil {
		t.Fatal("reported incomplete usage")
	}
}
