package main

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"log"
	"maps"
	"net/http/httptest"
	"os"
	"reflect"
	"strings"
	"testing"
	"time"
)

func TestYAMLMergeFixture(t *testing.T) {
	// Simulate an elapsed clock without sleeping or launching listeners.
	l := &lab{n: 20, start: time.Now().Add(-15 * time.Second), log: log.New(io.Discard, "", 0)}
	l.replaced.Store("")
	before := l.pod("direct", 0, 100)
	later := l.pod("direct", 0, l.rev())
	if !reflect.DeepEqual(before["metadata"], later["metadata"]) || reflect.DeepEqual(before["status"], later["status"]) {
		t.Fatal("a simulated 15-second editing pause must not invalidate the Pod revision")
	}
	meta := before["metadata"].(obj)
	path := "/api/v1/namespaces/default/pods/" + podName("direct", 0)
	get := httptest.NewRequest("GET", path, nil)
	get.Header.Set("Authorization", "Bearer synthetic-lab-token")
	w := httptest.NewRecorder()
	l.api("direct", w, get)
	baseline, err := json.Marshal(before)
	if err != nil || w.Code != 200 || !bytes.Equal(bytes.TrimSpace(w.Body.Bytes()), baseline) {
		t.Fatal("Pod GET diverged from the stored manifest as its watch status ticked")
	}
	patch := func(url string, body obj, want int) {
		t.Helper()
		data, err := json.Marshal(body)
		if err != nil {
			t.Fatal(err)
		}
		req := httptest.NewRequest("PATCH", path+url, bytes.NewReader(data))
		req.Header.Set("Authorization", "Bearer synthetic-lab-token")
		req.Header.Set("Content-Type", "application/merge-patch+json")
		w := httptest.NewRecorder()
		l.api("direct", w, req)
		if w.Code != want {
			t.Fatalf("expected PATCH status %d, got %d", want, w.Code)
		}
		if want == 200 {
			var reply obj
			if json.Unmarshal(w.Body.Bytes(), &reply) != nil {
				t.Fatal("invalid PATCH response")
			}
			actual, _ := json.Marshal(reply["status"])
			expected, _ := json.Marshal(before["status"])
			if !bytes.Equal(actual, expected) {
				t.Fatal("PATCH used a different Pod status than GET for the same object version")
			}
		}
	}
	pre := obj{"uid": meta["uid"], "resourceVersion": meta["resourceVersion"], "labels": obj{"team": "console"}}
	q := obj{"metadata": pre}
	patch("?dryRun=All", q, 200)
	patch("?dryRun=yes", q, 400)
	for _, k := range []string{"uid", "resourceVersion"} {
		bad := maps.Clone(pre)
		bad[k] = "changed"
		patch("", obj{"metadata": bad}, 409)
	}
	patch("", obj{"metadata": pre, "status": obj{"phase": "Failed"}}, 422)
	patch("", obj{"metadata": pre, "spec": obj{"nodeName": "other"}}, 422)
	containers := later["spec"].(obj)["containers"].([]obj)
	delete(containers[0], "env")
	patch("", obj{"metadata": pre, "spec": obj{"containers": containers}}, 422)
	if !reflect.DeepEqual(l.pod("direct", 0, 100), before) {
		t.Fatal("rejected patch or dry run modified state")
	}
	patch("", q, 200)
	patch("", q, 409)
	if l.pod("direct", 0, 108)["metadata"].(obj)["labels"].(obj)["team"] != "console" {
		t.Fatal("saved label missing")
	}
}

func yamlFixture(t *testing.T) (*lab, engineClient) {
	t.Helper()
	bin := os.Getenv("KH_ENGINE")
	if bin == "" {
		t.Skip("set KH_ENGINE to verify synthetic YAML edits")
	}
	l, err := setup(t.TempDir(), 20, io.Discard)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(l.close)
	return l, startEngine(t, bin, l)
}

// Never print the projection, patch, or response. Check every RPC result for
// accidental disclosure, including previews and uncertain-write verification.
func (c engineClient) yamlCall(t *testing.T, command string, q obj, state, stage string) mutationResult {
	t.Helper()
	raw := c.call(t, command, q, 15*time.Second)
	for _, marker := range []string{"LAB_MARKER", "synthetic-value-canary", configCanary, annotationCanary, binaryCanary} {
		if strings.Contains(raw, marker) {
			t.Fatalf("%s exposed a hidden %s field", command, q["resource"])
		}
	}
	var result mutationResult
	if json.Unmarshal([]byte(raw), &result) != nil || result.State != state || result.Stage != stage {
		t.Fatalf("%s %s expected %s/%s got %s/%s", command, q["resource"], state, stage, result.State, result.Stage)
	}
	return result
}

func yamlRequest(t *testing.T, base obj, before mutationResult, from, to string) obj {
	t.Helper()
	if !strings.Contains(before.Before, from) || before.ResourceVersion == "" {
		t.Fatalf("missing editable %s field", base["resource"])
	}
	q := maps.Clone(base)
	q["action"], q["resourceVersion"] = "apply", before.ResourceVersion
	q["yaml"] = strings.Replace(before.Before, from, to, 1)
	return q
}

func (c engineClient) yamlPreview(t *testing.T, q obj) obj {
	t.Helper()
	res := c.yamlCall(t, "previewMutation", q, "preview", "")
	if res.Token == "" || res.Before == res.After || res.ResourceVersion != q["resourceVersion"] {
		t.Fatal("bad edit preview")
	}
	confirm := maps.Clone(q)
	confirm["token"], confirm["confirmation"] = res.Token, q["namespace"].(string)+"/"+q["name"].(string)
	return confirm
}

func (c engineClient) yamlSave(t *testing.T, base obj, before mutationResult, from, to string) mutationResult {
	t.Helper()
	confirm := c.yamlPreview(t, yamlRequest(t, base, before, from, to))
	if still := c.yamlCall(t, "editDocument", base, "loaded", ""); still.Before != before.Before {
		t.Fatal("dry run persisted")
	}
	committed := c.yamlCall(t, "commitMutation", confirm, "committed", "")
	c.yamlCall(t, "checkMutation", confirm, "verified", "")
	saved := c.yamlCall(t, "editDocument", base, "loaded", "")
	if saved.ResourceVersion == before.ResourceVersion || saved.ResourceVersion != committed.ResourceVersion || !strings.Contains(saved.Before, to) {
		t.Fatal("saved projection missing", base["resource"])
	}
	doc := c.read(t, "document", base, "")
	if !strings.Contains(doc.Text, to) {
		t.Fatal("read-only view did not refresh", base["resource"])
	}
	return saved
}

func expectEditedImage(t *testing.T, watch events, name, image string) {
	t.Helper()
	deadline := time.Now().Add(4 * time.Second)
	for {
		changed := watch.wait(t, "online", time.Until(deadline))
		for _, p := range changed.Pods {
			if p.Name == name && len(p.Images) == 2 && p.Images[0] == image {
				return
			}
		}
	}
}

func TestEngineYAMLApply(t *testing.T) {
	l, c := yamlFixture(t)
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	for _, id := range []string{"tunnel", "direct"} {
		p := l.tunnelProfile("yaml-ssh")
		if id == "direct" {
			p = obj{"id": "yaml-direct", "file": l.files.Kubeconfig, "context": "direct-lab"}
		}
		stream := c.subscribe(t, ctx, p)
		stream.wait(t, "online", 8*time.Second)
		original := l.pod(id, 0, l.rev())
		name := podName(id, 0)
		base := objectRequest(p, "pods", "default", name, id+"-"+name)
		before := c.yamlCall(t, "editDocument", base, "loaded", "")
		if os.Getenv("KH_LONG") == "1" && id == "tunnel" {
			// Leave the projection open across three genuine WATCH ticks.
			for range 3 {
				stream.wait(t, "online", 8*time.Second)
			}
		}
		withLabel := c.yamlSave(t, base, before, "team: platform", "team: console")
		initialImage := podImage(apps[0], 0)
		newImage := "registry.example.invalid/team/api-gateway:2.0.0"
		changed := c.yamlSave(t, base, withLabel, initialImage, newImage)
		expectEditedImage(t, stream, name, newImage)
		current := l.pod(id, 0, l.rev())
		containers := current["spec"].(obj)["containers"].([]obj)
		old := original["spec"].(obj)["containers"].([]obj)
		if containers[0]["env"] == nil || !reflect.DeepEqual(containers[0]["env"], old[0]["env"]) ||
			!reflect.DeepEqual(containers[1], old[1]) || current["metadata"].(obj)["labels"].(obj)["team"] != "console" {
			t.Fatal("Pod lost environment, sidecar or label")
		}
		logRequest := maps.Clone(base)
		logRequest["container"] = "api-gateway"
		if !strings.Contains(c.read(t, "podLogs", logRequest, "").Text, "GET /readyz") {
			t.Fatal("logs failed after edit")
		}
		rollBack := c.yamlSave(t, base, changed, newImage, initialImage)
		c.yamlSave(t, base, rollBack, "team: console", "team: platform")
		expectEditedImage(t, stream, name, initialImage)
		for _, tc := range []struct{ resource, from, to string }{
			{"services", "targetPort: 8080", "targetPort: 9090"},
			{"ingresses", "host: api-gateway.", "host: edge."},
			{"replicasets", "replicas: 1", "replicas: 3"},
			{"jobs", "backoffLimit: 2", "backoffLimit: 4"},
			{"cronjobs", "suspend: false", "suspend: true"},
			{"persistentvolumeclaims", "storage: 32Gi", "storage: 48Gi"},
			{"configmaps", "labels: {}", "labels:\n    track: console"},
		} {
			var r catalogKind
			for _, k := range allKinds {
				if k.resource == tc.resource {
					r = k
					break
				}
			}
			item := l.currentSample(id, r, r.apps[0])
			meta := item["metadata"].(obj)
			query := objectRequest(p, r.resource, "default", meta["name"].(string), meta["uid"].(string))
			source := c.yamlCall(t, "editDocument", query, "loaded", "")
			if tc.resource == "services" {
				invalid := yamlRequest(t, query, source, tc.from, "targetPort: 65536")
				c.yamlCall(t, "previewMutation", invalid, "error", "validation")
			}
			edited := c.yamlSave(t, query, source, tc.from, tc.to)
			if tc.resource == "configmaps" {
				payload := c.yamlPreview(t, yamlRequest(t, query, edited, "region: local", "region: staging"))
				c.yamlCall(t, "commitMutation", payload, "committed", "")
				c.yamlCall(t, "checkMutation", payload, "verified", "")
				now := l.currentSample(id, r, r.apps[0])
				wantData := maps.Clone(item["data"].(obj))
				wantData["region"] = "staging"
				if !reflect.DeepEqual(now["data"], wantData) || !reflect.DeepEqual(now["binaryData"], item["binaryData"]) ||
					!reflect.DeepEqual(now["metadata"].(obj)["annotations"], meta["annotations"]) {
					t.Fatal("ConfigMap lost protected fields")
				}
				latest := c.yamlCall(t, "editDocument", query, "loaded", "")
				remove := c.yamlPreview(t, yamlRequest(t, query, latest, tc.to, tc.from))
				c.yamlCall(t, "commitMutation", remove, "committed", "")
				if len(l.currentSample(id, r, r.apps[0])["metadata"].(obj)["labels"].(obj)) != 0 {
					t.Fatal("merge patch did not remove label")
				}
			}
		}
		t.Log(id, "eight resource types verified by preview, save, read-back and read-only check")
	}
}

func TestEngineYAMLApplyFailures(t *testing.T) {
	l, c := yamlFixture(t)
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	p := l.tunnelProfile("yaml-errors")
	c.subscribe(t, ctx, p).wait(t, "online", 8*time.Second)
	name := podName("tunnel", 0)
	base := objectRequest(p, "pods", "default", name, "tunnel-"+name)
	before := c.yamlCall(t, "editDocument", base, "loaded", "")
	q := yamlRequest(t, base, before, "team: platform", "team: regression")
	for _, field := range []string{"uid", "resourceVersion"} {
		wrong := maps.Clone(q)
		wrong[field] = "replaced"
		c.yamlCall(t, "previewMutation", wrong, "error", "stale")
	}
	if l.workloads.previews.Load() != 0 {
		t.Fatal("stale identity reached API write")
	}
	for _, tc := range []struct{ mode, stage string }{
		{"write-invalid", "validation"}, {"write-forbidden", "rbac"}, {"write-stale", "stale"}, {"write-conflict", "stale"}, {"write-missing", "stale"},
	} {
		confirm := c.yamlPreview(t, q)
		count := l.workloads.commits.Load()
		l.setMode(t, tc.mode)
		c.yamlCall(t, "commitMutation", confirm, "error", tc.stage)
		l.setMode(t, "normal")
		if tc.mode != "write-stale" {
			count++
		}
		if l.workloads.commits.Load() != count {
			t.Fatalf("wrong number of commit attempts for %s", tc.mode)
		}
	}
	first, second := c.yamlPreview(t, q), c.yamlPreview(t, q)
	commits := l.workloads.commits.Load()
	l.setMode(t, "write-unknown")
	c.yamlCall(t, "commitMutation", first, "ambiguous", "ambiguous")
	l.setMode(t, "normal")
	c.yamlCall(t, "checkMutation", first, "verified", "")
	c.yamlCall(t, "commitMutation", first, "error", "stale")
	c.yamlCall(t, "commitMutation", second, "error", "stale")
	if l.workloads.commits.Load() != commits+1 {
		t.Fatal("uncertain or superseded commit was retried")
	}
}
