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
			if loaded.State != "loaded" || !strings.Contains(loaded.Before, "annotation-canary") ||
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
			input.ResourceVersion = loaded.ResourceVersion
			// Even a mixture of allowed and protected changes cannot get as
			// far as a server dry run.
			good := strings.Replace(loaded.Before, oldValue, newValue, 1)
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
