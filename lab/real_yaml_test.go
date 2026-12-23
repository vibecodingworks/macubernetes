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

// Compare the API's full spec and hidden fields independently of the engine's
// editable projection. The isolated API has no scheduler, controller or kubelet.
type realEditObject struct {
	Metadata struct {
		UID, ResourceVersion string
		Labels, Annotations  map[string]string
	}
	Spec             obj
	Data, BinaryData map[string]string
	Immutable        bool
}

func checkRealYAML(t *testing.T, c engineClient, profile obj, request func(string, string, string) (int, string)) {
	t.Helper()
	const pod = `"spec":{
		"containers":[
			{"name":"app","image":"local.invalid/app:1","env":[{"name":"PRIVATE_FIXTURE","value":"hidden-env-fixture"}]},
			{"name":"sidecar","image":"local.invalid/sidecar:1"}
		],
		"initContainers":[{"name":"setup","image":"local.invalid/setup:1"}]
	}`
	const service = `"spec":{"selector":{"app":"test"},"ports":[{"name":"http","port":80,"targetPort":8080}]}`
	const configMap = `"data":{
		"setting":"level-before",
		"obsolete":"remove-me",
		"internal-token":"hidden-data-fixture",
		"registry.json":"{\"auths\":{\"registry.invalid\":{\"auth\":\"hidden-login-fixture\"}}}"
	},"binaryData":{"file":"AP8BAgM="}`
	for _, tc := range []struct {
		resource, kind, fields, from, to string
		hidden                           []string
	}{
		{"pods", "Pod", pod, "local.invalid/app:1", "local.invalid/app:2", []string{"PRIVATE_FIXTURE", "hidden-env-fixture"}},
		{"services", "Service", service, "targetPort: 8080", "targetPort: 9090", nil},
		{"configmaps", "ConfigMap", configMap, "setting: level-before", "setting: level-after",
			[]string{"hidden-data-fixture", "hidden-login-fixture", "AP8BAgM="}},
	} {
		t.Run("edit-"+tc.resource, func(t *testing.T) {
			name := "edit-" + tc.resource
			collection := "/api/v1/namespaces/default/" + tc.resource
			path := collection + "/" + name
			hidden := append(tc.hidden, "hidden-annotation-fixture")
			body := fmt.Sprintf(`{"apiVersion":"v1","kind":%q,"metadata":{
				"name":%q,"labels":{"track":"track-before","keep":"untouched"},
				"annotations":{"example.com/note":"hidden-annotation-fixture"}
			},%s}`, tc.kind, name, tc.fields)
			if code, _ := request("POST", collection, body); code != 201 {
				t.Fatalf("create %s fixture: HTTP %d", tc.kind, code)
			}
			get := func() realEditObject {
				t.Helper()
				code, raw := request("GET", path, "")
				var current realEditObject
				if code != 200 || json.Unmarshal([]byte(raw), &current) != nil || current.Metadata.UID == "" || current.Metadata.ResourceVersion == "" {
					t.Fatalf("read %s from isolated API: HTTP %d", tc.kind, code)
				}
				for _, marker := range hidden {
					if !strings.Contains(raw, marker) {
						t.Fatalf("missing protected %s field on the API server", tc.kind)
					}
				}
				return current
			}
			call := func(command string, q obj, state, stage string) mutationResult {
				t.Helper()
				raw := c.call(t, command, q, 15*time.Second)
				for _, marker := range hidden {
					if strings.Contains(raw, marker) {
						t.Fatalf("%s disclosed a protected %s field", command, tc.kind)
					}
				}
				var result mutationResult
				if json.Unmarshal([]byte(raw), &result) != nil || result.State != state || result.Stage != stage {
					t.Fatalf("%s on %s: expected %q/%q, received %q/%q", command, tc.kind, state, stage, result.State, result.Stage)
				}
				return result
			}

			original := get()
			base := objectRequest(profile, tc.resource, "default", name, original.Metadata.UID)
			preview := func(current realEditObject) obj {
				t.Helper()
				doc := call("editDocument", base, "loaded", "")
				if doc.ResourceVersion != current.Metadata.ResourceVersion || !strings.Contains(doc.Before, "track-before") || (tc.from != "" && !strings.Contains(doc.Before, tc.from)) {
					t.Fatal("editor did not return the live version, label and editable fields")
				}
				edited := strings.Replace(doc.Before, "track-before", "track-after", 1)
				if tc.from != "" {
					edited = strings.Replace(edited, tc.from, tc.to, 1)
				}
				if tc.kind == "ConfigMap" {
					if !strings.Contains(doc.Before, "obsolete: remove-me") ||
						!strings.Contains(doc.Before, "#   internal-token") || !strings.Contains(doc.Before, "#   file") ||
						!strings.Contains(doc.Before, "#   registry.json") {
						t.Fatal("ConfigMap editor omitted the removable key or protected key notes")
					}
					edited = strings.Replace(edited, "  obsolete: remove-me", "  added: new-entry", 1)
				}
				q := maps.Clone(base)
				q["action"], q["resourceVersion"], q["yaml"] = "apply", doc.ResourceVersion, edited
				// A syntactically valid document can still be invalid for the
				// Kubernetes API. A rejected dry run must never authorize a write.
				if tc.kind == "Service" && current.Metadata.ResourceVersion == original.Metadata.ResourceVersion {
					invalid := maps.Clone(q)
					invalid["yaml"] = strings.Replace(edited, tc.to, "targetPort: 65536", 1)
					rejected := call("previewMutation", invalid, "error", "validation")
					if rejected.Token != "" || !reflect.DeepEqual(current, get()) {
						t.Fatal("invalid Service port changed the stored object or received a token")
					}
				}
				plan := call("previewMutation", q, "preview", "")
				if plan.ResourceVersion != doc.ResourceVersion || plan.Token == "" || plan.Expires <= time.Now().Unix() ||
					plan.Before != doc.Before || !strings.Contains(plan.After, "track-after") || (tc.to != "" && !strings.Contains(plan.After, tc.to)) {
					t.Fatal("dry run omitted the expected changes or their authorization")
				}
				if !reflect.DeepEqual(current, get()) {
					t.Fatal("dry run changed the stored object")
				}
				q["token"], q["confirmation"] = plan.Token, "default/"+name
				return q
			}

			// An unrelated write after preview must invalidate the entire plan.
			stale := preview(original)
			if code, _ := request("PATCH", path, `{"metadata":{"labels":{"other":"raced"}}}`); code != 200 {
				t.Fatalf("intervening update: HTTP %d", code)
			}
			raced := get()
			if raced.Metadata.ResourceVersion == original.Metadata.ResourceVersion || raced.Metadata.Labels["other"] != "raced" {
				t.Fatal("intervening write did not change the resource version")
			}
			call("commitMutation", stale, "error", "stale")
			if !reflect.DeepEqual(raced, get()) {
				t.Fatal("stale editor overwrote a concurrent change")
			}

			confirm := preview(raced)
			saved := call("commitMutation", confirm, "committed", "")
			if saved.ResourceVersion == "" || saved.ResourceVersion == raced.Metadata.ResourceVersion {
				t.Fatal("successful write did not advance the resource version")
			}
			checked := call("checkMutation", confirm, "verified", "")
			call("commitMutation", confirm, "error", "stale")
			loaded := call("editDocument", base, "loaded", "")
			if loaded.ResourceVersion != saved.ResourceVersion || checked.ResourceVersion != saved.ResourceVersion ||
				!strings.Contains(loaded.Before, "track-after") || (tc.to != "" && !strings.Contains(loaded.Before, tc.to)) {
				t.Fatal("read-only verification and editor reload disagree with the committed object")
			}

			// Build the expected full state from the API response before saving.
			// In particular this includes generated Service addresses, Pod env,
			// other containers, annotations and both kinds of ConfigMap payload.
			raced.Metadata.ResourceVersion = saved.ResourceVersion
			raced.Metadata.Labels["track"] = "track-after"
			switch tc.kind {
			case "Pod":
				raced.Spec["containers"].([]any)[0].(obj)["image"] = tc.to
			case "Service":
				raced.Spec["ports"].([]any)[0].(obj)["targetPort"] = float64(9090)
			case "ConfigMap":
				raced.Data["setting"], raced.Data["added"] = "level-after", "new-entry"
				delete(raced.Data, "obsolete")
			}
			if !reflect.DeepEqual(raced, get()) {
				t.Fatal("live object differs from the reviewed changes or protected content was lost")
			}
			t.Log(tc.kind, "verified masked YAML, dry run, conflict, commit, readback and replay rejection")
			if tc.kind != "ConfigMap" {
				return
			}

			if code, _ := request("PATCH", path, `{"immutable":true}`); code != 200 {
				t.Fatalf("make ConfigMap immutable: HTTP %d", code)
			}
			immutable := get()
			doc := call("editDocument", base, "loaded", "")
			if !immutable.Immutable || !strings.Contains(doc.Before, "此 ConfigMap 不可变") ||
				strings.Contains(doc.Before, "level-after") || strings.Contains(doc.Before, "new-entry") {
				t.Fatal("immutable ConfigMap editor did not restrict payload editing")
			}
			q := maps.Clone(base)
			q["action"], q["resourceVersion"] = "apply", doc.ResourceVersion
			q["yaml"] = strings.Replace(doc.Before, "data: {}", "data:\n  setting: overwrite", 1)
			rejected := call("previewMutation", q, "error", "protected")
			if rejected.Token != "" || !reflect.DeepEqual(immutable, get()) {
				t.Fatal("immutable ConfigMap payload was modified or authorized")
			}
			q["yaml"] = strings.Replace(doc.Before, "track-after", "track-immutable", 1)
			plan := call("previewMutation", q, "preview", "")
			if plan.Token == "" || !reflect.DeepEqual(immutable, get()) {
				t.Fatal("immutable ConfigMap label dry run wrote to storage or omitted its receipt")
			}
			delete(q, "yaml")
			q["token"], q["confirmation"] = plan.Token, "default/"+name
			saved = call("commitMutation", q, "committed", "")
			immutable.Metadata.ResourceVersion = saved.ResourceVersion
			immutable.Metadata.Labels["track"] = "track-immutable"
			if !reflect.DeepEqual(immutable, get()) {
				t.Fatal("saving an immutable ConfigMap label changed other fields")
			}
			t.Log("verified immutable ConfigMap rejects payload edits and preserves data during label edits")
		})
	}
}
