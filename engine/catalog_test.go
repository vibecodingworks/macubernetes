package main

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"reflect"
	"strings"
	"sync/atomic"
	"testing"
	"time"
	"unicode/utf8"

	"github.com/vibecodingworks/macubernetes/engine/pb"
	"sigs.k8s.io/yaml"
)

func readRPC(t *testing.T, s *server, cmd string, q any, out any) {
	t.Helper()
	raw, _ := json.Marshal(q)
	rsp, err := s.Call(t.Context(), &pb.Request{Token: "test", Command: cmd, Payload: string(raw)})
	if err != nil || rsp.Error != "" || json.Unmarshal([]byte(rsp.Payload), out) != nil {
		t.Fatalf("invalid %s reply: %v, %v", cmd, rsp, err)
	}
	var fields map[string]json.RawMessage
	json.Unmarshal([]byte(rsp.Payload), &fields)
	keys := []string{"text", "stage", "error", "truncated"}
	if cmd == "catalog" {
		keys = []string{"items", "stage", "error"}
	} else if cmd == "customResourceList" {
		keys = []string{"items", "stage", "error", "apiVersion", "kind", "scope", "resource"}
	}
	for _, key := range keys {
		if fields[key] == nil || string(fields[key]) == "null" {
			t.Fatalf("missing %s", key)
		}
	}
}

func TestCatalogTitles(t *testing.T) {
	cases := []struct{ resource, body, status, ready, detail string }{
		{"deployments", `"spec":{"replicas":3,"template":{"spec":{"containers":[{"image":"test:1"}]}}},"status":{"readyReplicas":2}`, "Progressing", "2/3", "test:1"},
		{"statefulsets", `"spec":{"replicas":0},"status":{}`, "ScaledDown", "0/0", ""},
		{"replicasets", `"spec":{},"status":{"readyReplicas":1}`, "Ready", "1/1", ""},
		{"daemonsets", `"status":{"numberReady":2,"desiredNumberScheduled":3}`, "Progressing", "2/3", ""},
		{"jobs", `"spec":{"completions":2},"status":{"active":1,"succeeded":1}`, "Running", "1/2", ""},
		{"cronjobs", `"spec":{"suspend":true,"schedule":"0 * * * *"},"status":{"active":[{},{}]}`, "Suspended", "2", "0 * * * *"},
		{"services", `"spec":{"clusterIP":"10.2.0.1","ports":[{"port":80}]}`, "ClusterIP", "80/TCP", "10.2.0.1"},
		{"ingresses", `"spec":{"rules":[{"host":"one.invalid"}]},"status":{"loadBalancer":{"ingress":[{"hostname":"local.invalid"}]}}`, "Default", "local.invalid", "one.invalid"},
		{"events", `"type":"Warning","reason":"Synthetic","message":"token=must-hide","involvedObject":{"kind":"Pod","name":"example"}`, "Warning", "1", "Pod/example · Synthetic · [REDACTED]"},
	}
	for _, tc := range cases {
		t.Run(tc.resource, func(t *testing.T) {
			var obj catalogObject
			if err := json.Unmarshal([]byte("{"+tc.body+"}"), &obj); err != nil {
				t.Fatal(err)
			}
			item := obj.item(tc.resource)
			if item.Status != tc.status || item.Ready != tc.ready || item.Detail != tc.detail {
				t.Fatalf("got %+v", item)
			}
			raw, _ := json.Marshal(item)
			var fields map[string]any
			json.Unmarshal(raw, &fields)
			for _, k := range []string{"name", "namespace", "uid", "detail", "ready", "status", "created"} {
				if _, ok := fields[k]; !ok {
					t.Fatalf("missing field %s", k)
				}
			}
		})
	}
}

func TestCatalogScopesAndPaging(t *testing.T) {
	var deny atomic.Bool
	s, p, _ := resourceFixture(t, func(w http.ResponseWriter, r *http.Request) {
		if r.Method != "GET" || r.URL.Path != "/prefix/apis/apps/v1/namespaces/development/deployments" || r.URL.Query().Get("limit") == "" {
			http.Error(w, "unexpected path", 400)
			return
		}
		switch r.URL.Query().Get("continue") {
		case "":
			fmt.Fprint(w, `{"kind":"DeploymentList","metadata":{"resourceVersion":"2","continue":"a+&="},"items":[{"metadata":{"name":"z","uid":"z","namespace":"development"}}]}`)
		case "a+&=":
			if deny.Load() {
				http.Error(w, "do-not-disclose", 403)
				return
			}
			fmt.Fprint(w, `{"kind":"DeploymentList","metadata":{"resourceVersion":"2"},"items":[{"metadata":{"name":"a","uid":"a","namespace":"development","creationTimestamp":"1970-01-01T00:00:05Z"}}]}`)
		default:
			http.Error(w, "invalid continuation", 400)
		}
	})
	q := readQuery{Profile: p, Resource: "deployments"}
	var got catalogResult
	readRPC(t, s, "catalog", q, &got)
	if got.Error != "" || len(got.Items) != 2 || got.Items[0].UID != "a" || got.Items[0].Created != 5 {
		t.Fatalf("bad list %+v", got)
	}
	deny.Store(true)
	readRPC(t, s, "catalog", q, &got)
	if got.Stage != "rbac" || !strings.Contains(got.Error, "list deployments") || strings.Contains(got.Error, "do-not-disclose") || len(got.Items) != 0 {
		t.Fatalf("bad denial %+v", got)
	}
	deny.Store(false)
	readRPC(t, s, "catalog", q, &got)
	if got.Error != "" || len(got.Items) != 2 {
		t.Fatal("resource failure affected session")
	}
}

func TestRejectUnsafeReadQueries(t *testing.T) {
	var requests atomic.Int32
	s, p, _ := resourceFixture(t, func(w http.ResponseWriter, r *http.Request) {
		requests.Add(1)
		http.Error(w, "must not be reached", 418)
	})
	for _, resource := range []string{"secrets", "configmaps/status", "pods/log", "../secrets", "pods%2Flog", ""} {
		q := readQuery{Profile: p, Resource: resource, Name: "example", UID: "x"}
		if result := s.catalog(t.Context(), q); result.Stage != "config" {
			t.Fatalf("allowed catalog %q", resource)
		}
		if result := s.readText(t.Context(), q, false); result.Stage != "config" {
			t.Fatalf("allowed document %q", resource)
		}
	}
	for _, q := range []readQuery{
		{Profile: p, Resource: "pods", Name: "example"},
		{Profile: p, Resource: "pods", Name: "example", UID: "x", Namespace: "other"},
		{Profile: p, Resource: "pods", Name: "example/../../secrets", UID: "x"},
		{Profile: p, Resource: "pods", Name: "..", UID: "x"},
	} {
		for _, logs := range []bool{false, true} {
			if result := s.readText(t.Context(), q, logs); result.Stage != "config" {
				t.Fatalf("accepted invalid request: %+v", result)
			}
		}
	}
	for _, tail := range []int{-1, 0, maxTailLines + 1} {
		q := readQuery{Profile: p, Resource: "pods", Name: "example", UID: "x", Tail: &tail}
		if result := s.readText(t.Context(), q, true); result.Stage != "config" {
			t.Fatal("allowed invalid limit")
		}
	}
	if got := s.catalog(t.Context(), readQuery{Profile: p, Resource: "jobs", Namespace: "other"}); got.Stage != "config" {
		t.Fatal("allowed another namespace")
	}
	if requests.Load() != 0 {
		t.Fatal("unsafe request reached API")
	}
}

func TestDocumentIdentityAndKubeYAML(t *testing.T) {
	src := `{"apiVersion":"apps/v1","kind":"Deployment",
 "metadata":{"name":"test","namespace":"development","uid":"1","resourceVersion":"73","labels":{"app":"visible","api_key":"hide-me"},"managedFields":[{"manager":"hide-managed-fields"}],"annotations":{"kubectl.kubernetes.io/last-applied-configuration":"hide-me","custom":"hide-me"}},
 "spec":{"template":{"metadata":{"annotations":{"kubectl.kubernetes.io/last-applied-configuration":"hide-me"}},"spec":{
 "containers":[{"name":"demo","command":["hide-me"],"args":["--test","hide-me"],"env":[{"name":"PLAIN","value":"hide-me"}],
 "livenessProbe":{"httpGet":{"httpHeaders":[{"name":"example","value":"hide-me"}]}}}]}}},
 "status":{"message":"https://admin:hide-me@local.invalid","fixtureNumber":9223372036854775807}}`
	var objectGets atomic.Int32
	var deleting atomic.Bool
	s, p, _ := resourceFixture(t, func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodGet || r.URL.Path != "/prefix/apis/apps/v1/namespaces/development/deployments/test" {
			http.NotFound(w, r)
			return
		}
		objectGets.Add(1)
		if deleting.Load() {
			fmt.Fprint(w, strings.Replace(src, `"resourceVersion":"73"`, `"resourceVersion":"74","deletionTimestamp":"2026-01-02T03:04:05Z"`, 1))
			return
		}
		fmt.Fprint(w, src)
	})
	q := readQuery{Profile: p, Resource: "deployments", Name: "test", UID: "1"}
	var out textResult
	readRPC(t, s, "document", q, &out)
	if out.Error != "" || out.Truncated || !strings.Contains(out.Text, "visible") || !strings.Contains(out.Text, "kind: Deployment") {
		t.Fatal(out)
	}
	if out.EditVersion != "73" || out.EditHint == "" || objectGets.Load() != 1 {
		t.Fatal("document and edit baseline must come from the same authorized GET")
	}
	converted, err := yaml.YAMLToJSON([]byte(out.Text))
	want := decodeWorkload([]byte(src))
	delete(want.meta(), "managedFields")
	if err != nil || !reflect.DeepEqual(decodeWorkload(converted), want) ||
		strings.Contains(out.Text, "hide-managed-fields") || strings.Contains(out.Text, redacted) {
		t.Fatal("document differs from the original Kubernetes object after managedFields omission")
	}
	deleting.Store(true)
	out = textResult{}
	readRPC(t, s, "document", q, &out)
	if out.Error != "" || out.Text == "" || out.EditVersion != "" || out.EditHint != "" {
		t.Fatal("deleting resource should be visible without an edit baseline")
	}
	q.UID = "replaced"
	readRPC(t, s, "document", q, &out)
	if out.Stage != "stale" || out.Text != "" {
		t.Fatal("document crossed UID boundary")
	}
}

func TestLogIdentityAndCaps(t *testing.T) {
	for _, mode := range []string{"tail", "forbidden", "replacement", "wrong-id", "multiple", "byte-cap", "invalid-container", "pre-check-denied", "post-check-denied"} {
		t.Run(mode, func(t *testing.T) {
			var checks, logs atomic.Int32
			s, p, _ := resourceFixture(t, func(w http.ResponseWriter, r *http.Request) {
				if r.Method != "GET" {
					http.Error(w, "unexpected method", 405)
					return
				}
				switch r.URL.Path {
				case "/prefix/api/v1/namespaces/development/pods/one":
					id := "uid"
					n := checks.Add(1)
					if mode == "replacement" && n > 1 {
						id = "replacement"
					}
					if mode == "pre-check-denied" || mode == "post-check-denied" && n > 1 {
						http.Error(w, "do-not-disclose", 403)
						return
					}
					fmt.Fprintf(w, `{"kind":"Pod","metadata":{"name":"one","namespace":"development","uid":%q},"spec":{"containers":[{"name":"primary"},{"name":"sidecar"}]}}`, id)
				case "/prefix/api/v1/namespaces/development/pods/one/log":
					logs.Add(1)
					q := r.URL.Query()
					if q.Get("follow") != "false" || q.Get("tailLines") != "2" || q.Get("previous") != "true" || q.Get("container") != "sidecar" || q.Get("limitBytes") != "1048576" {
						http.Error(w, "bad parameters", 400)
						return
					}
					if mode == "forbidden" {
						http.Error(w, "do-not-disclose", 403)
						return
					}
					if mode == "byte-cap" {
						fmt.Fprint(w, strings.Repeat("界", 400000))
						return
					}
					fmt.Fprint(w, "prior\nauthorization: Bearer do-not-disclose\nlatest\n")
				default:
					http.NotFound(w, r)
				}
			})
			lines := 2
			q := readQuery{Profile: p, Resource: "pods", Name: "one", UID: "uid", Previous: true, Tail: &lines, Container: "sidecar"}
			if mode == "multiple" {
				q.Container = ""
			}
			if mode == "invalid-container" {
				q.Container = "missing"
			}
			if mode == "wrong-id" {
				q.UID = "different"
			}
			var out textResult
			readRPC(t, s, "podLogs", q, &out)
			if strings.Contains(out.Text+out.Error, "do-not-disclose") {
				t.Fatal("credential escaped")
			}
			switch mode {
			case "tail":
				if !out.Truncated || out.Text != "[REDACTED]\nlatest\n" || checks.Load() != 2 {
					t.Fatal(out)
				}
			case "byte-cap":
				if !out.Truncated || len(out.Text) > maxLogBytes || len(out.Text) < maxLogBytes-4 || !utf8.ValidString(out.Text) {
					t.Fatalf("bad truncation: %d bytes", len(out.Text))
				}
			case "replacement", "wrong-id":
				if out.Stage != "stale" || out.Text != "" || mode == "wrong-id" && logs.Load() != 0 {
					t.Fatal("UID validation failed", out)
				}
			case "multiple", "invalid-container":
				if out.Stage != "config" || logs.Load() != 0 {
					t.Fatal("invalid container requested", out)
				}
			case "forbidden", "pre-check-denied", "post-check-denied":
				if out.Stage != "rbac" || out.Text != "" || out.ReadDenied != (mode != "forbidden") {
					t.Fatal("permission denial failed", out)
				}
				if mode == "pre-check-denied" && logs.Load() != 0 {
					t.Fatal("requested logs without Pod access")
				}
			}
		})
	}
}

func TestDetailCancellation(t *testing.T) {
	entered := make(chan struct{})
	s, p, stop := resourceFixture(t, func(w http.ResponseWriter, r *http.Request) { close(entered); <-r.Context().Done() })
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	done := make(chan textResult, 1)
	go func() {
		done <- s.readText(ctx, readQuery{Profile: p, Resource: "services", Name: "test", UID: "uid"}, false)
	}()
	select {
	case <-entered:
	case <-time.After(2 * time.Second):
		t.Fatal("not started")
	}
	stop()
	select {
	case out := <-done:
		if out.Stage != "session" || out.Text != "" {
			t.Fatal("late reply accepted")
		}
	case <-time.After(2 * time.Second):
		t.Fatal("session cancellation not propagated")
	}
}
