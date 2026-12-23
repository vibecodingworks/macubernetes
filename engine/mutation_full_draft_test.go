package main

import (
	"encoding/json"
	"strings"
	"testing"
)

func TestFullDraftDisplaysAndVerifiesProtectedFields(t *testing.T) {
	for _, resource := range []string{"pods", "configmaps"} {
		t.Run(resource, func(t *testing.T) {
			s, input, fixture := mergeFixture(t, resource)
			input.FullDocument = true
			read := func(q mutationRequest) (r mutationResult) {
				t.Helper()
				response, err := s.Call(t.Context(), testRequest(t, "editDocument", q))
				if err != nil {
					t.Fatal(err)
				}
				if err = json.Unmarshal([]byte(response.Payload), &r); err != nil {
					t.Fatal(err)
				}
				return r
			}
			loaded := read(input)
			snapshot := s.readText(t.Context(), readQuery{
				Profile: input.Profile, Resource: input.Resource, Namespace: input.Namespace, Name: input.Name, UID: input.UID,
			}, false)
			if loaded.State != "loaded" || snapshot.Error != "" || snapshot.EditVersion != loaded.ResourceVersion ||
				snapshot.Text != loaded.Before || !strings.Contains(loaded.Before, "annotation-canary") ||
				!strings.Contains(loaded.Before, "label-canary") || strings.Contains(loaded.Before, redacted) {
				t.Fatal("expected a full source object")
			}
			oldValue, newValue, sensitive := "app:1", "app:2", "env-canary"
			if resource == "configmaps" {
				oldValue, newValue, sensitive = "value-before", "value-after", "data-canary"
			}
			if !strings.Contains(loaded.Before, sensitive) {
				t.Fatal("the full editor omitted an authorized value")
			}
			input.ResourceVersion = snapshot.EditVersion
			// Even a mixture of allowed and protected changes cannot get as
			// far as a server dry run.
			good := strings.Replace(snapshot.Text, oldValue, newValue, 1)
			input.YAML = strings.Replace(good, sensitive, "unauthorized-change", 1)
			if r := callMutation(t, s, "previewMutation", input); r.State != "error" {
				t.Fatal("accepted a modified protected field")
			}
			fixture.expect(t, 0, 0)
			input.YAML = good
			preview := callMutation(t, s, "previewMutation", input)
			if preview.State != "preview" || strings.Contains(preview.Before+preview.After, sensitive) {
				t.Fatal("did not get a scoped dry-run diff", preview.Stage, preview.Error)
			}
			input.YAML, input.Token, input.Confirmation = "", preview.Token, "development/web"
			wrongMode := input
			wrongMode.FullDocument = false
			if r := callMutation(t, s, "commitMutation", wrongMode); r.State != "error" {
				t.Fatal("accepted a receipt under a different editor mode")
			}
			if r := callMutation(t, s, "commitMutation", input); r.State != "committed" {
				t.Fatal("full document change was not committed", r.Stage, r.Error)
			}
			fixture.expect(t, 1, 1)
			again := read(input)
			if again.State != "error" || again.Stage != "stale" {
				t.Fatal("old version accepted after full draft commit")
			}
			input.ResourceVersion = ""
			readback := read(input)
			if !strings.Contains(readback.Before, sensitive) || !strings.Contains(readback.Before, newValue) {
				t.Fatal("allowed edit or protected field was not preserved")
			}
		})
	}
}

func TestFullDraftAllowsAutomountServiceAccountTokenFlag(t *testing.T) {
	s, q, lab := mutationFixture(t, "apply")
	const key = "automountServiceAccountToken"
	spec := fields(fields(lab.obj.spec()["template"])["spec"])
	spec[key] = true
	container := fields(spec["containers"].([]any)[0])
	container["args"] = []any{"arg-canary"}
	container["env"] = []any{map[string]any{"name": "LAB", "value": "env-canary"}}

	q.FullDocument = true
	loaded := s.mutate(t.Context(), "editDocument", q)
	if loaded.State != "loaded" || !strings.Contains(loaded.Before, key+": true") ||
		!strings.Contains(loaded.Before, "arg-canary") || !strings.Contains(loaded.Before, "env-canary") {
		t.Fatal("complete Deployment YAML omitted original fields", loaded.Stage)
	}
	good := strings.Replace(loaded.Before, key+": true", key+": false", 1)
	q.ResourceVersion = loaded.ResourceVersion
	for _, guarded := range []string{"env-canary", "arg-canary"} {
		q.YAML = strings.Replace(good, guarded, "unauthorized-change", 1)
		if r := callMutation(t, s, "previewMutation", q); r.Stage != "protected" {
			t.Fatal("allowed a protected container field to change", r.Stage)
		}
	}
	lab.expect(t, 0, 0)
	q.YAML = good
	preview := callMutation(t, s, "previewMutation", q)
	if preview.State != "preview" || !strings.Contains(preview.After, key+": false") {
		t.Fatal("did not preview the boolean flag change", preview.Stage)
	}
	q.YAML, q.Token, q.Confirmation = "", preview.Token, q.Namespace+"/"+q.Name
	if result := callMutation(t, s, "commitMutation", q); result.State != "committed" {
		t.Fatal("could not save the boolean flag change", result.Stage)
	}
	lab.expect(t, 1, 1)
	flags := visibleEditFields(map[string]any{key: "ordinary-text", "password": true})
	if len(flags) != 0 {
		t.Fatal("allowed a string under a flag name or a boolean under an unrelated key")
	}
}
