package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestCredentialScopeTracksEffectiveIdentity(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "token")
	p := Profile{ID: "first", Context: "one", File: "managed://first", BaseDir: dir,
		ConfigText: localConfigText + "    tokenFile: token\n"}
	resolveScope := func(token string, profile Profile) string {
		t.Helper()
		if err := os.WriteFile(path, []byte(token), 0600); err != nil {
			t.Fatal(err)
		}
		c, bad := resolve(t.Context(), profile)
		if bad != nil {
			t.Fatal(bad)
		}
		scope := c.credentialScope(profile)
		if len(scope) != 64 || strings.Contains(scope, "synthetic") {
			t.Fatal("expected an opaque boundary for a mutable source")
		}
		return scope
	}
	first := resolveScope("synthetic-one", p)
	if resolveScope("synthetic-one\n", p) != first {
		t.Fatal("a retry with the same credential must keep offline data")
	}
	if resolveScope("synthetic-two", p) == first {
		t.Fatal("different credentials must not reuse protected data")
	}
	p.ID = "second"
	if resolveScope("synthetic-one", p) == first {
		t.Fatal("scope must be private to the instance")
	}
}
