package main

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"reflect"
	"strings"
	"testing"

	"sigs.k8s.io/yaml"
)

func TestConfigMapKeyValueReadAndEdit(t *testing.T) {
	s, q, lab := mergeFixture(t, "configmaps")
	read := readQuery{Profile: q.Profile, Resource: q.Resource, Namespace: q.Namespace, Name: q.Name, UID: q.UID}
	if reply := s.readText(context.Background(), read, false); reply.ConfigMap != nil ||
		!strings.Contains(reply.Text, "value-before") || !strings.Contains(reply.Text, "data-canary") ||
		!strings.Contains(reply.Text, "c2FtcGxl") {
		t.Fatal("complete YAML read omitted fields or added a structured data projection")
	}
	read.ConfigMapData = true
	snapshot := s.readText(context.Background(), read, false)
	if snapshot.Stage != "" || snapshot.ConfigMap == nil || snapshot.ConfigMap.Text["item"] != "value-before" ||
		!reflect.DeepEqual(snapshot.ConfigMap.Protected, []string{"api-token"}) ||
		!reflect.DeepEqual(snapshot.ConfigMap.Binary, []string{"payload"}) {
		t.Fatal("ConfigMap data projection was incomplete")
	}
	loaded := callMutation(t, s, "editDocument", q)
	if loaded.ConfigMap == nil || !reflect.DeepEqual(snapshot.ConfigMap, loaded.ConfigMap) {
		t.Fatal("structured view and edit disagree")
	}
	q.ResourceVersion = loaded.ResourceVersion
	for _, invalid := range []map[string]any{
		{"api-token": "value"}, {"payload": "value"}, {"item": nil}, {"item": 1},
	} {
		q.ConfigMapData = invalid
		if reply := callMutation(t, s, "previewMutation", q); reply.State != "error" {
			t.Fatal("accepted protected name or non-string value")
		}
	}
	const multiline = "first\nsecond\r\n\u0085\u2028\u2029\n"
	q.ConfigMapData = map[string]any{"item": multiline, "empty": "", "numeric": "0042", "yes": "true"}
	preview := callMutation(t, s, "previewMutation", q)
	if preview.State != "preview" || preview.Token == "" || lab.commits != 0 {
		t.Fatal("could not preview key changes", preview.Stage)
	}
	q.Token, q.Confirmation, q.ConfigMapData = preview.Token, q.Namespace+"/"+q.Name, nil
	if commit := callMutation(t, s, "commitMutation", q); commit.State != "committed" {
		t.Fatal("could not commit key changes", commit.Stage)
	}
	data := fields(lab.obj["data"])
	if !reflect.DeepEqual(data, map[string]any{
		"item": multiline, "empty": "", "numeric": "0042", "yes": "true", "api-token": "data-canary",
	}) || fields(lab.obj["binaryData"])["payload"] != "c2FtcGxl" || fields(lab.obj.meta()["labels"])["env"] != "dev" {
		t.Fatal("key edit changed unrelated fields or failed to preserve text exactly")
	}
	q.ConfigMapData = map[string]any{"item": "stale"}
	if reply := callMutation(t, s, "previewMutation", q); reply.Stage != "stale" {
		t.Fatal("accepted outdated version")
	}
}

var mergeSamples = map[string]struct {
	version, kind, spec string
}{
	"pods":                   {"v1", "Pod", `{"nodeName":"node-canary","containers":[{"name":"app","image":"app:1","env":[{"name":"ENV","value":"env-canary"}],"resources":{"limits":{"cpu":"1"}}},{"name":"proxy","image":"proxy:1","args":["arg-canary"]}],"initContainers":[{"name":"init","image":"init:1","command":["command-canary"]}]}`},
	"configmaps":             {"v1", "ConfigMap", ""},
	"services":               {"v1", "Service", `{"clusterIP":"10.1.2.3","ports":[{"port":80,"targetPort":8080}]}`},
	"ingresses":              {"networking.k8s.io/v1", "Ingress", `{"ingressClassName":"web"}`},
	"replicasets":            {"apps/v1", "ReplicaSet", `{"replicas":1,"template":{"spec":{"containers":[{"env":[{"name":"TEST","value":"env-canary"}]}]}}}`},
	"jobs":                   {"batch/v1", "Job", `{"parallelism":1}`},
	"cronjobs":               {"batch/v1", "CronJob", `{"schedule":"0 0 * * *"}`},
	"persistentvolumeclaims": {"v1", "PersistentVolumeClaim", `{"resources":{"requests":{"storage":"1Gi"}}}`},
}

func mergeFixture(t *testing.T, resource string) (*server, mutationRequest, *mutationLab) {
	t.Helper()
	sample := mergeSamples[resource]
	obj := decodeWorkload([]byte(`{"metadata":{"name":"web","namespace":"development","uid":"u1","resourceVersion":"42","labels":{"env":"dev","macubernetes.io/protect":"true","internal-token":"label-canary"},"ownerReferences":[{"name":"owner-canary","uid":"owner-uid","kind":"ReplicaSet","controller":true}],"annotations":{"sensitive":"annotation-canary"}}}`))
	obj["apiVersion"], obj["kind"] = sample.version, sample.kind
	if resource == "configmaps" {
		obj["data"] = map[string]any{"item": "value-before", "remove": "unused", "api-token": "data-canary"}
		obj["binaryData"] = map[string]any{"payload": "c2FtcGxl"}
	} else {
		obj["spec"] = map[string]any(decodeWorkload([]byte(sample.spec)))
	}
	prefix := "/prefix/apis/" + sample.version
	if sample.version == "v1" {
		prefix = "/prefix/api/v1"
	}
	path := prefix + "/namespaces/development/" + resource + "/web"
	lab := &mutationLab{t: t, obj: obj}
	s, p, _ := resourceFixture(t, func(w http.ResponseWriter, r *http.Request) {
		lab.mu.Lock()
		defer lab.mu.Unlock()
		if r.URL.Path != path {
			t.Error("wrong endpoint", r.URL.Path)
			http.NotFound(w, r)
			return
		}
		if r.Method == "GET" {
			lab.reads++
			switch lab.mode {
			case "uid":
				lab.obj.meta()["uid"] = "replacement"
			case "version":
				lab.obj.meta()["resourceVersion"] = "99"
			case "hidden":
				fields(lab.obj.meta()["annotations"])["sensitive"] = "different-canary"
			case "missing":
				http.Error(w, "api-canary", 404)
				return
			}
			json.NewEncoder(w).Encode(lab.obj)
			return
		}
		params := r.URL.Query()
		dry := params.Get("dryRun") == "All"
		if dry {
			lab.previews++
		} else {
			lab.commits++
		}
		if r.Method != "PATCH" || r.Header.Get("Content-Type") != "application/merge-patch+json" || params.Get("fieldValidation") != "Strict" ||
			params.Has("force") || params.Has("fieldManager") || params.Has("dryRun") != dry {
			t.Error("not a strict update-only merge")
		}
		raw, _ := io.ReadAll(r.Body)
		patch := decodeWorkload(raw)
		if patch.meta()["uid"] != "u1" || patch.version() != "42" {
			t.Error("missing UID/RV guards")
		}
		if strings.Contains(string(raw), "owner-canary") || strings.Contains(string(raw), "label-canary") || strings.Contains(string(raw), "annotation-canary") ||
			resource != "pods" && strings.Contains(string(raw), "canary") {
			t.Error("unrelated fields in patch")
		}
		if resource == "configmaps" && (patch["binaryData"] != nil || patch["immutable"] != nil || fields(patch["data"])["api-token"] != nil) {
			t.Error("attempt to write protected payload")
		}
		switch lab.mode {
		case "conflict":
			http.Error(w, "api-canary", 409)
			return
		case "forbidden":
			http.Error(w, "api-canary", 403)
			return
		case "invalid":
			http.Error(w, "api-canary", 422)
			return
		}
		next := workload(expectedFields(lab.obj, patch))
		if resource == "pods" {
			for _, key := range []string{"containers", "initContainers"} {
				for i, old := range lab.obj.spec()[key].([]any) {
					item := fields(next.spec()[key].([]any)[i])
					for k, v := range fields(old) {
						if k != "image" && !reflect.DeepEqual(v, item[k]) {
							t.Error("container field lost", k)
						}
					}
				}
			}
		}
		switch lab.mode {
		case "inject":
			if resource == "configmaps" {
				next["data"] = map[string]any{"extra": "injection-canary"}
			} else {
				next.spec()["extra"] = "injection-canary"
			}
		case "owner":
			delete(next.meta(), "ownerReferences")
		}
		if !dry {
			next.meta()["resourceVersion"] = "43"
			lab.obj = next
			if lab.mode == "unknown" {
				panic(http.ErrAbortHandler)
			}
		}
		json.NewEncoder(w).Encode(next)
	})
	return s, mutationRequest{Profile: p, Resource: resource, Action: "apply", Name: "web", Namespace: p.Namespace, UID: "u1"}, lab
}

func mergeInput(t *testing.T, s *server, q mutationRequest) mutationRequest {
	t.Helper()
	reply := callMutation(t, s, "editDocument", q)
	if reply.State != "loaded" || reply.ResourceVersion != "42" {
		t.Fatal(reply.State, reply.Stage)
	}
	raw, err := yaml.YAMLToJSONStrict([]byte(reply.Before))
	if err != nil {
		t.Fatal(err)
	}
	obj := decodeWorkload(raw)
	if q.Resource == "configmaps" && (!strings.Contains(reply.Before, "#   api-token") || !strings.Contains(reply.Before, "#   payload") ||
		strings.Contains(reply.Before, "data-canary") || strings.Contains(reply.Before, "c2FtcGxl") || obj["binaryData"] != nil || fields(obj["data"])["item"] != "value-before") {
		t.Fatal("missing text data or protected payload was exposed")
	}
	labels := fields(obj.meta()["labels"])
	delete(labels, "env")
	labels["team"] = "ops"
	switch q.Resource {
	case "configmaps":
		data := fields(obj["data"])
		data["item"], data["added"] = "value-after", "test string"
		delete(data, "remove")
	case "pods":
		for _, key := range []string{"containers", "initContainers"} {
			for _, item := range obj.spec()[key].([]any) {
				if len(fields(item)) != 2 {
					t.Fatal("expected name and image only")
				}
			}
			fields(obj.spec()[key].([]any)[0])["image"] = "changed:2"
		}
	case "services":
		fields(obj.spec()["ports"].([]any)[0])["targetPort"] = 8081
	case "replicasets":
		if _, ok := obj.spec()["template"]; ok {
			t.Fatal("sensitive template exposed")
		}
		obj.spec()["replicas"] = 2
	case "ingresses":
		obj.spec()["ingressClassName"] = "internal"
	case "jobs":
		obj.spec()["parallelism"] = 2
	case "cronjobs":
		obj.spec()["schedule"] = "1 0 * * *"
	case "persistentvolumeclaims":
		fields(fields(obj.spec()["resources"])["requests"])["storage"] = "2Gi"
	}
	raw, _ = json.Marshal(obj)
	src, err := yaml.JSONToYAML(raw)
	if err != nil {
		t.Fatal(err)
	}
	q.YAML, q.ResourceVersion = string(src), reply.ResourceVersion
	return q
}

func TestMutationMergeResources(t *testing.T) {
	for resource := range mergeSamples {
		t.Run(resource, func(t *testing.T) {
			s, q, lab := mergeFixture(t, resource)
			q = previewFixture(t, s, mergeInput(t, s, q))
			lab.expect(t, 1, 0)
			s.mu.Lock()
			plan := s.mutations[q.Token]
			s.mu.Unlock()
			if strings.Contains(string(plan.body), "canary") {
				t.Fatal("hidden data retained in plan")
			}
			if got := callMutation(t, s, "commitMutation", q); got.State != "committed" || got.ResourceVersion != "43" {
				t.Fatal(got.State, got.Stage)
			}
			if got := callMutation(t, s, "checkMutation", q); got.State != "verified" {
				t.Fatal(got.State, got.Stage)
			}
			if resource == "configmaps" || resource == "persistentvolumeclaims" {
				var doc textResult
				readRPC(t, s, "document", readQuery{Profile: q.Profile, Resource: resource, Namespace: q.Namespace, UID: q.UID, Name: q.Name}, &doc)
				if doc.Error != "" || !strings.Contains(doc.Text, "team: ops") ||
					!strings.Contains(doc.Text, "annotation-canary") ||
					(resource == "configmaps" && (!strings.Contains(doc.Text, "data-canary") || !strings.Contains(doc.Text, "c2FtcGxl"))) {
					t.Fatal("complete YAML readback omitted the label or an unchanged field")
				}
			}
			if got := callMutation(t, s, "commitMutation", q); got.Stage != "stale" {
				t.Fatal("replay accepted")
			}
			lab.expect(t, 1, 1)
			lab.mu.Lock()
			defer lab.mu.Unlock()
			labels := fields(lab.obj.meta()["labels"])
			if labels["team"] != "ops" || labels["env"] != nil || labels["internal-token"] != "label-canary" || labels["macubernetes.io/protect"] != "true" {
				t.Fatal("label edit affected hidden/protected fields")
			}
			if resource == "configmaps" {
				data := fields(lab.obj["data"])
				if data["item"] != "value-after" || data["added"] != "test string" || data["api-token"] != "data-canary" || data["remove"] != nil || fields(lab.obj["binaryData"])["payload"] != "c2FtcGxl" {
					t.Fatal("ConfigMap text edits were not isolated from protected entries")
				}
			}
		})
	}
}

func TestMutationMergeConfigMapEmbeddedCredentials(t *testing.T) {
	s, q, lab := mergeFixture(t, "configmaps")
	protected := map[string]string{
		"settings.yaml": "transport:\n  privateKey: audit-canary\n",
		"settings.json": `{"tls":{"clientKey":"audit-canary"}}`,
		"settings.ini":  "tls.signing_key=audit-canary\n",
		"settings.flow": "peers: [{ca-key: audit-canary}]\n",
	}
	data := fields(lab.obj["data"])
	for key, value := range protected {
		data[key] = value
	}
	data["logging.yaml"] = "output:\n  level: INFO\n  publicKey: visible\n"
	reply := callMutation(t, s, "editDocument", q)
	if reply.State != "loaded" || strings.Contains(reply.Before, "audit-canary") || !strings.Contains(reply.Before, "publicKey: visible") {
		t.Fatal("embedded credentials were exposed or ordinary settings were hidden")
	}
	for key := range protected {
		if !strings.Contains(reply.Before, "#   "+key+"\n") {
			t.Fatalf("missing protected key note for %s", key)
		}
	}
	q = mergeInput(t, s, q)
	raw, err := yaml.YAMLToJSONStrict([]byte(q.YAML))
	if err != nil {
		t.Fatal(err)
	}
	obj := decodeWorkload(raw)
	for _, injection := range []struct{ key, content string }{
		{"new.yaml", "transport:\n  privateKey: foreign\n"},
		{"settings.yaml", "replacement"},
	} {
		fields(obj["data"])[injection.key] = injection.content
		edited, err := json.Marshal(obj)
		if err != nil {
			t.Fatal(err)
		}
		attempt := q
		attempt.YAML = string(edited)
		if got := callMutation(t, s, "previewMutation", attempt); got.State != "error" || got.Token != "" {
			t.Fatalf("protected edit was accepted for %s", injection.key)
		}
		delete(fields(obj["data"]), injection.key)
	}
	lab.expect(t, 0, 0)
	q = previewFixture(t, s, q)
	if got := callMutation(t, s, "commitMutation", q); got.State != "committed" {
		t.Fatal(got.State, got.Stage)
	}
	if got := callMutation(t, s, "checkMutation", q); got.State != "verified" {
		t.Fatal(got.State, got.Stage)
	}
	lab.expect(t, 1, 1)
	lab.mu.Lock()
	defer lab.mu.Unlock()
	got := fields(lab.obj["data"])
	if got["item"] != "value-after" || got["logging.yaml"] != data["logging.yaml"] {
		t.Fatal("ordinary settings were changed unexpectedly")
	}
	for key, value := range protected {
		if got[key] != value {
			t.Fatalf("protected content changed for %s", key)
		}
	}
}

func TestMutationMergeTamper(t *testing.T) {
	for _, resource := range []string{"pods", "configmaps", "replicasets"} {
		s, q, lab := mergeFixture(t, resource)
		q = mergeInput(t, s, q)
		raw, _ := yaml.YAMLToJSONStrict([]byte(q.YAML))
		cases := []func(workload){
			func(o workload) { o.meta()["uid"] = "different" },
			func(o workload) { o.meta()["name"] = "different" },
			func(o workload) { o.meta()["resourceVersion"] = "41" },
			func(o workload) { o.meta()["annotations"] = map[string]any{} },
			func(o workload) { o["status"] = map[string]any{} },
			func(o workload) { delete(fields(o.meta()["labels"]), "macubernetes.io/protect") },
			func(o workload) { fields(o.meta()["labels"])["internal-token"] = "replacement" },
		}
		switch resource {
		case "pods":
			cases = append(cases,
				func(o workload) { a := o.spec()["containers"].([]any); a[0], a[1] = a[1], a[0] },
				func(o workload) { delete(o.spec(), "initContainers") },
				func(o workload) { fields(o.spec()["containers"].([]any)[0])["env"] = []any{} },
				func(o workload) { fields(o.spec()["containers"].([]any)[0])["image"] = "" },
				func(o workload) { o.spec()["nodeName"] = "different" },
			)
		case "configmaps":
			cases = append(cases,
				func(o workload) { o["data"] = nil },
				func(o workload) { o["binaryData"] = nil },
				func(o workload) { o["immutable"] = false },
				func(o workload) { fields(o["data"])["api-token"] = "replacement" },
				func(o workload) { fields(o["data"])["payload"] = "overlap" },
				func(o workload) { fields(o["data"])["item"] = 1 },
				func(o workload) { fields(o["data"])["item"] = "redis://example-only@local.invalid" },
				func(o workload) { fields(o["data"])["item"] = redacted },
			)
		case "replicasets":
			cases = append(cases, func(o workload) { o.spec()["replicas"] = 10001 }, func(o workload) { o.spec()["template"] = map[string]any{} })
		}
		for i, modify := range cases {
			obj := decodeWorkload(raw)
			modify(obj)
			data, _ := json.Marshal(obj)
			q.YAML = string(data)
			if got := callMutation(t, s, "previewMutation", q); got.State != "error" || got.Token != "" {
				t.Fatalf("tamper accepted %s %d", resource, i)
			}
		}
		for _, action := range []string{"delete", "restart", "scale"} {
			q.Action = action
			if got := callMutation(t, s, "previewMutation", q); got.Stage != "config" {
				t.Fatal("unexpected action")
			}
		}
		lab.expect(t, 0, 0)
	}
}

func TestMutationMergeFailures(t *testing.T) {
	for _, resource := range []string{"pods", "configmaps"} {
		for mode, stage := range map[string]string{"inject": "protected", "owner": "protected", "forbidden": "rbac", "invalid": "validation", "version": "stale", "uid": "stale", "hidden": "stale", "missing": "api", "conflict": "stale", "unknown": "ambiguous"} {
			t.Run(resource+"/"+mode, func(t *testing.T) {
				s, q, lab := mergeFixture(t, resource)
				q = mergeInput(t, s, q)
				switch mode {
				case "inject", "owner", "forbidden", "invalid":
					lab.set(mode)
					got := callMutation(t, s, "previewMutation", q)
					if got.Stage != stage || got.Token != "" {
						t.Fatal(got.State, got.Stage)
					}
					lab.expect(t, 1, 0)
					return
				}
				q = previewFixture(t, s, q)
				lab.set(mode)
				got := callMutation(t, s, "commitMutation", q)
				if got.Stage != stage {
					t.Fatal(got.State, got.Stage)
				}
				if got := callMutation(t, s, "commitMutation", q); got.Stage != "stale" {
					t.Fatal("replayed failed request")
				}
				if mode == "unknown" && callMutation(t, s, "checkMutation", q).State != "verified" {
					t.Fatal("readback failed")
				}
				if mode == "conflict" || mode == "unknown" {
					lab.expect(t, 1, 1)
				} else {
					lab.expect(t, 1, 0)
				}
			})
		}
	}
}
