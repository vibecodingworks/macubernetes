package main

import (
	"encoding/json"
	"fmt"
	"maps"
	"reflect"
	"strings"
	"testing"
	"time"
)

// Only called by the disposable loopback control plane. The independent API
// client sees the complete stored template, including fields hidden from RPCs.
func checkRealMaskedDeployment(t *testing.T, c engineClient, profile obj, request func(string, string, string) (int, string)) {
	t.Helper()
	const collection = "/apis/apps/v1/namespaces/default/deployments"
	const name = "edit-masked"
	const path = collection + "/" + name
	const body = `{
		"apiVersion":"apps/v1","kind":"Deployment",
		"metadata":{"name":"edit-masked","labels":{"track":"track-before","keep":"unchanged"},
			"annotations":{"example.com/owner":"hidden-owner-fixture"}},
		"spec":{"replicas":2,"minReadySeconds":1,"selector":{"matchLabels":{"app":"edit-masked"}},
			"template":{"metadata":{"labels":{"app":"edit-masked"},
				"annotations":{"example.com/config":"hidden-template-fixture"}},
				"spec":{"containers":[
					{"name":"app","image":"local.invalid/app:1",
						"env":[{"name":"SETTING","value":"hidden-env-fixture"}],
						"command":["/hidden-command-fixture"],"args":["--setting","hidden-arg-fixture"]},
					{"name":"sidecar","image":"local.invalid/sidecar:1",
						"env":[{"name":"FLAG","value":"hidden-sidecar-fixture"}]}],
					"initContainers":[{"name":"setup","image":"local.invalid/setup:1","args":["hidden-init-fixture"]}]
				}
			}
		}
	}`
	if code, _ := request("POST", collection, body); code != 201 {
		t.Fatalf("create masked Deployment: HTTP %d", code)
	}
	get := func() realEditObject {
		t.Helper()
		code, raw := request("GET", path, "")
		var current realEditObject
		if code != 200 || json.Unmarshal([]byte(raw), &current) != nil || current.Metadata.UID == "" || current.Metadata.ResourceVersion == "" {
			t.Fatalf("read masked Deployment: HTTP %d", code)
		}
		for _, marker := range []string{"hidden-owner-fixture", "hidden-template-fixture", "hidden-env-fixture",
			"hidden-command-fixture", "hidden-arg-fixture", "hidden-sidecar-fixture", "hidden-init-fixture"} {
			if !strings.Contains(raw, marker) {
				t.Fatal("API object is missing a protected fixture field")
			}
		}
		return current
	}
	call := func(command string, q obj, state, stage string) mutationResult {
		t.Helper()
		raw := c.call(t, command, q, 15*time.Second)
		if strings.Contains(raw, "hidden-") {
			t.Fatalf("%s exposed protected Deployment content", command)
		}
		var result mutationResult
		if json.Unmarshal([]byte(raw), &result) != nil || result.State != state || result.Stage != stage {
			t.Fatalf("%s expected %q/%q, received %q/%q", command, state, stage, result.State, result.Stage)
		}
		return result
	}
	original := get()
	base := objectRequest(profile, "deployments", "default", name, original.Metadata.UID)
	preview := func(current realEditObject) obj {
		t.Helper()
		doc := call("editDocument", base, "loaded", "")
		if doc.ResourceVersion != current.Metadata.ResourceVersion || !strings.Contains(doc.Before, "track-before") ||
			!strings.Contains(doc.Before, "local.invalid/app:1") || !strings.Contains(doc.Before, "replicas: 2") ||
			!strings.Contains(doc.Before, "minReadySeconds: 1") {
			t.Fatal("masked editor omitted the current version, labels, image or replicas")
		}
		q := maps.Clone(base)
		q["action"], q["resourceVersion"] = "apply", doc.ResourceVersion
		q["yaml"] = strings.NewReplacer("track-before", "track-after", "local.invalid/app:1", "local.invalid/app:2",
			"replicas: 2", "replicas: 3", "minReadySeconds: 1", "minReadySeconds: 4").Replace(doc.Before)
		plan := call("previewMutation", q, "preview", "")
		if plan.Token == "" || plan.Expires <= time.Now().Unix() || plan.ResourceVersion != doc.ResourceVersion ||
			plan.Before != doc.Before || !strings.Contains(plan.After, "track-after") ||
			!strings.Contains(plan.After, "local.invalid/app:2") || !strings.Contains(plan.After, "replicas: 3") ||
			!strings.Contains(plan.After, "minReadySeconds: 4") ||
			!reflect.DeepEqual(current, get()) {
			t.Fatal("invalid masked preview or dry run changed persisted data")
		}
		// Match the native client: confirmation contains the receipt, never the manifest.
		delete(q, "yaml")
		q["token"], q["confirmation"] = plan.Token, "default/"+name
		return q
	}

	// Change only a hidden field while the first preview is open.
	stale := preview(original)
	if code, _ := request("PATCH", path, `{"spec":{"template":{"metadata":{"annotations":{"example.com/race":"hidden-race-fixture"}}}}}`); code != 200 {
		t.Fatalf("concurrent template change: HTTP %d", code)
	}
	raced := get()
	annotations := raced.Spec["template"].(obj)["metadata"].(obj)["annotations"].(obj)
	if raced.Metadata.ResourceVersion == original.Metadata.ResourceVersion || annotations["example.com/race"] != "hidden-race-fixture" {
		t.Fatal("concurrent update failed to advance the stored template")
	}
	call("commitMutation", stale, "error", "stale")
	// Also exercise the API race after a final preflight with the old UID/RV.
	oldPatch := fmt.Sprintf(`{"metadata":{"uid":%q,"resourceVersion":%q},"spec":{"replicas":3}}`, original.Metadata.UID, original.Metadata.ResourceVersion)
	if code, _ := request("PATCH", path, oldPatch); code != 409 || !reflect.DeepEqual(raced, get()) {
		t.Fatalf("stale PATCH must leave the Deployment unchanged: HTTP %d", code)
	}

	confirm := preview(raced)
	saved := call("commitMutation", confirm, "committed", "")
	checked := call("checkMutation", confirm, "verified", "")
	call("commitMutation", confirm, "error", "stale")
	if saved.ResourceVersion == "" || saved.ResourceVersion == raced.Metadata.ResourceVersion || checked.ResourceVersion != saved.ResourceVersion {
		t.Fatal("committed and verified Deployment versions disagree")
	}
	// Construct the exact expected state starting from the API object, not the
	// editable projection. This covers server defaults and both untouched containers.
	raced.Metadata.ResourceVersion = saved.ResourceVersion
	raced.Metadata.Labels["track"] = "track-after"
	raced.Spec["replicas"] = float64(3)
	raced.Spec["minReadySeconds"] = float64(4)
	raced.Spec["template"].(obj)["spec"].(obj)["containers"].([]any)[0].(obj)["image"] = "local.invalid/app:2"
	if !reflect.DeepEqual(raced, get()) {
		t.Fatal("the saved Deployment differs outside the reviewed label, image, replica count and minimum ready time")
	}
	t.Log("verified masked Deployment dry run, stale preview, HTTP 409, commit, full readback and replay rejection")

	doc := call("editDocument", base, "loaded", "")
	q := maps.Clone(base)
	q["action"], q["resourceVersion"] = "apply", doc.ResourceVersion
	q["yaml"] = strings.Replace(doc.Before, "replicas: 3", "replicas: 4", 1)
	plan := call("previewMutation", q, "preview", "")
	delete(q, "yaml")
	q["token"], q["confirmation"] = plan.Token, "default/"+name
	if code, _ := request("DELETE", path, `{"propagationPolicy":"Background"}`); code != 200 && code != 202 {
		t.Fatalf("delete original Deployment: HTTP %d", code)
	}
	if code, _ := request("POST", collection, body); code != 201 {
		t.Fatalf("recreate Deployment: HTTP %d", code)
	}
	replacement := get()
	if replacement.Metadata.UID == original.Metadata.UID {
		t.Fatal("replacement reused the original Deployment UID")
	}
	call("commitMutation", q, "error", "stale")
	oldUID := fmt.Sprintf(`{"metadata":{"uid":%q,"resourceVersion":%q},"spec":{"replicas":4}}`, original.Metadata.UID, replacement.Metadata.ResourceVersion)
	code, _ := request("PATCH", path, oldUID)
	if (code != 409 && code != 422) || !reflect.DeepEqual(replacement, get()) {
		t.Fatalf("PATCH with old UID must leave the replacement unchanged: HTTP %d", code)
	}
	t.Logf("verified stale masked Deployment receipt and old UID (HTTP %d) rejected after same-name replacement", code)
}
