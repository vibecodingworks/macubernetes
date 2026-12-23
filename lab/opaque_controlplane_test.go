package main

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"maps"
	"slices"
	"testing"
)

// Called only by the disposable, loopback-bound control plane. Management
// uses the same authenticated engine RPCs as the UI. A second client checks
// actual persisted state, independently of preview and commit responses.
func checkRealOpaque(t *testing.T, client engineClient, profile obj, request func(string, string, string) (int, string)) {
	t.Helper()
	probe := newOpaqueProbe()
	probe.client = client
	var suffix [6]byte
	if _, err := rand.Read(suffix[:]); err != nil {
		t.Fatal("cannot generate a distinct test object name")
	}
	name := "macubernetes-accept-" + hex.EncodeToString(suffix[:])
	path := "/api/v1/namespaces/default/secrets/" + name
	create := probe.create(profile, name)
	original := map[string]string{"first": probe.encoded[0], "spare": probe.encoded[1]}
	updated := map[string]string{"first": probe.encoded[2], "empty": ""}

	// Compare inside the process. Never print request/response bodies,
	// keys, input values, receipts or application error messages.
	type identity struct{ Name, Namespace, UID, ResourceVersion string }
	persisted := func(want map[string]string) identity {
		t.Helper()
		code, body := request("GET", path, "")
		if want == nil {
			if code != 404 {
				t.Fatalf("expected absent Opaque Secret, HTTP %d", code)
			}
			return identity{}
		}
		var item struct {
			Kind, APIVersion, Type string
			Metadata               identity
			Data                   map[string]string
		}
		if code != 200 || json.Unmarshal([]byte(body), &item) != nil || item.Kind != "Secret" || item.APIVersion != "v1" ||
			item.Type != "Opaque" || item.Metadata.Name != name || item.Metadata.Namespace != "default" ||
			item.Metadata.UID == "" || item.Metadata.ResourceVersion == "" || !maps.Equal(item.Data, want) {
			t.Fatalf("unexpected persisted Opaque Secret, HTTP %d", code)
		}
		return item.Metadata
	}
	readKeys := func(want identity, keys ...string) obj {
		t.Helper()
		selected := probe.find(t, profile, name, true)
		if selected["uid"] != want.UID {
			t.Fatal("metadata list disagrees with stored UID")
		}
		result := probe.call(t, "secretKeys", selected, "loaded", "")
		if result.ResourceVersion != want.ResourceVersion || !slices.Equal(result.Keys, keys) {
			t.Fatal("key-only response does not match the stored object")
		}
		selected["resourceVersion"] = want.ResourceVersion
		return selected
	}
	commit := func(q obj) {
		t.Helper()
		probe.call(t, "commitSecret", q, "committed", "")
	}
	createFresh := func() identity {
		t.Helper()
		preview := probe.confirm(t, create)
		persisted(nil)
		commit(preview)
		return persisted(original)
	}
	persisted(nil)
	before := createFresh()
	first := readKeys(before, "first", "spare")
	edit := maps.Clone(first)
	edit["action"] = "edit"
	edit["edits"] = []obj{
		{"key": "first", "operation": "update", "valueBase64": probe.encoded[2]},
		{"key": "spare", "operation": "remove"},
		{"key": "empty", "operation": "add", "valueBase64": ""},
	}
	preview := probe.confirm(t, edit)
	if persisted(original) != before {
		t.Fatal("edit preview changed the stored object")
	}
	commit(preview)
	after := persisted(updated)
	if after.UID != before.UID || after.ResourceVersion == before.ResourceVersion {
		t.Fatal("edit did not preserve UID and advance resourceVersion")
	}
	probe.call(t, "previewSecret", edit, "error", "stale")
	current := readKeys(after, "empty", "first")
	// Keep two still-valid previews across a delete/recreate cycle.
	oldEdit := maps.Clone(current)
	oldEdit["action"] = "edit"
	oldEdit["edits"] = []obj{{"key": "spare", "operation": "add", "valueBase64": probe.encoded[1]}}
	editReceipt := probe.confirm(t, oldEdit)
	current["action"] = "delete"
	remove, staleRemove := probe.confirm(t, current), probe.confirm(t, current)
	if persisted(updated) != after {
		t.Fatal("delete preview changed the stored object")
	}
	commit(remove)
	persisted(nil)

	replacement := createFresh()
	if replacement.UID == after.UID {
		t.Fatal("replacement reused old UID")
	}
	probe.call(t, "commitSecret", editReceipt, "error", "stale")
	probe.call(t, "commitSecret", staleRemove, "error", "stale")
	if persisted(original) != replacement {
		t.Fatal("a stale preview changed the replacement object")
	}

	// Model replacement after the last client-side GET as well. Send the
	// same old preconditions to the API and verify that they reject both
	// methods without altering the new object.
	pre := obj{"uid": after.UID, "resourceVersion": after.ResourceVersion}
	for _, attempt := range []struct {
		method string
		body   obj
	}{
		{"PATCH", obj{"metadata": pre, "data": obj{"spare": nil}}},
		{"DELETE", obj{"apiVersion": "v1", "kind": "DeleteOptions", "preconditions": pre, "propagationPolicy": "Background"}},
	} {
		body, err := json.Marshal(attempt.body)
		if err != nil {
			t.Fatal("unable to encode stale preconditions")
		}
		code, _ := request(attempt.method, path, string(body))
		if code != 409 && code != 422 {
			t.Fatalf("stale Secret %s returned HTTP %d", attempt.method, code)
		}
		if persisted(original) != replacement {
			t.Fatal("stale API write affected a replacement object")
		}
		t.Logf("stale Secret %s rejected with HTTP %d, replacement unchanged", attempt.method, code)
	}
	last := readKeys(replacement, "first", "spare")
	last["action"] = "delete"
	commit(probe.confirm(t, last))
	persisted(nil)
	probe.find(t, profile, name, false)
	t.Log("verified Opaque Secret dry runs, create, edit, key list, delete and same-name replacement protection")
}
