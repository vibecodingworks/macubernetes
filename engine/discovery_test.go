package main

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"reflect"
	"strconv"
	"strings"
	"syscall"
	"testing"

	"github.com/vibecodingworks/macubernetes/engine/pb"
)

const localConfigText = `apiVersion: v1
kind: Config
current-context: one
clusters:
- name: local
  cluster:
    server: https://local.invalid
contexts:
- name: one
  context: {cluster: local, user: local}
- name: empty
  context: {cluster: local, user: local, namespace: sandbox}
users:
- name: local
  user:
`

func writeTestSource(t *testing.T, name, text string, mode os.FileMode) {
	t.Helper()
	if err := os.WriteFile(name, []byte(text), mode); err != nil {
		t.Fatal(err)
	}
}

func TestDiscoverUsesOnlyHomeReadOnly(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	dir := filepath.Join(home, ".kube")
	// This valid source outside ~/.kube must be ignored, even if requested over
	// RPC, present in KUBECONFIG or linked from inside the discovery directory.
	outside := filepath.Join(home, "unrelated")
	config := localConfigText + "    token: test-token-never-returned\n"
	writeTestSource(t, outside, config, 0600)
	t.Setenv("KUBECONFIG", outside)
	srv := server{token: "test"}
	payload, _ := json.Marshal(Profile{File: home, BaseDir: home})
	scan := func() []configSource {
		t.Helper()
		r, err := srv.Call(t.Context(), &pb.Request{Token: "test", Command: "discover", Payload: string(payload)})
		if err != nil || r.Error != "" || strings.Contains(r.Payload, "test-token-never-returned") {
			t.Fatalf("discovery error: %v", err)
		}
		var out []configSource
		if err := json.Unmarshal([]byte(r.Payload), &out); err != nil || out == nil {
			t.Fatal("expected array", err)
		}
		return out
	}
	if got := scan(); len(got) != 0 {
		t.Fatal("scanned payload or KUBECONFIG")
	}
	if _, err := os.Lstat(dir); !os.IsNotExist(err) {
		t.Fatal("created missing .kube directory")
	}
	if err := os.MkdirAll(filepath.Join(dir, "cache"), 0700); err != nil {
		t.Fatal(err)
	}
	path := func(name string) string { return filepath.Join(dir, name) }
	writeTestSource(t, path("config"), config, 0400)
	writeTestSource(t, path("cache/nested"), config, 0400)
	writeTestSource(t, path(".hidden"), config, 0400)
	writeTestSource(t, path("not-a-config"), "unrelated yaml", 0400)
	writeTestSource(t, path("large"), config+strings.Repeat(" ", maxManagedBytes), 0400)
	writeTestSource(t, path("zz-test"), config, 0400)
	execConfig := localConfigText + `    exec:
      apiVersion: client.authentication.k8s.io/v1
      command: ./probe
      interactiveMode: Never
`
	writeTestSource(t, path("a.yaml"), execConfig, 0400)
	marker := filepath.Join(home, "invoked")
	writeTestSource(t, path("probe"), "#!/bin/sh\ntouch \""+marker+"\"\n", 0700)
	if err := os.Symlink(outside, path("link")); err != nil {
		t.Fatal(err)
	}
	if err := syscall.Mkfifo(path("pipe"), 0600); err != nil {
		t.Fatal(err)
	}
	before, _ := os.Stat(path("config"))
	want := []configSource{{path("config"), 2}, {path("a.yaml"), 2}, {path("zz-test"), 2}}
	for range 2 {
		if got := scan(); !reflect.DeepEqual(got, want) {
			t.Fatalf("invalid discovery: %+v", got)
		}
	}
	after, _ := os.Stat(path("config"))
	original, _ := os.ReadFile(path("config"))
	if before.Mode() != after.Mode() || before.ModTime() != after.ModTime() || string(original) != config {
		t.Fatal("discovery wrote kubeconfig")
	}
	if _, err := os.Stat(marker); !os.IsNotExist(err) {
		t.Fatal("discovery executed a plugin")
	}
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if _, err := discoverDirectory(ctx, dir); err == nil {
		t.Fatal("ignored cancellation")
	}
	// No symlink traversal at the root either.
	if err := os.Rename(dir, filepath.Join(home, "moved")); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(filepath.Join(home, "moved"), dir); err != nil {
		t.Fatal(err)
	}
	if got := scan(); len(got) != 0 {
		t.Fatal("followed symlinked .kube root")
	}
}

func TestManagedNeverFallsBackToDisk(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	if err := os.Mkdir(filepath.Join(home, ".kube"), 0700); err != nil {
		t.Fatal(err)
	}
	local := localConfigText + "    token: unrelated-default\n"
	file := filepath.Join(home, ".kube", "config")
	writeTestSource(t, file, local, 0400)
	t.Setenv("KUBECONFIG", file)
	p := Profile{File: "managed://isolated", Context: "one"}
	for _, text := range []string{"", " ", local + strings.Repeat(" ", maxManagedBytes), localConfigText + "    tokenFile: token.example\n", strings.Replace(local, "server:", "certificate-authority: ca.pem\n    server:", 1)} {
		p.ConfigText = text
		if _, err := Inspect(p); err == nil {
			t.Fatal("ambiguous, missing or oversized managed source accepted")
		}
	}
	p.ConfigText = localConfigText + "    token: managed-exclusive\n"
	p.BaseDir = "relative"
	if _, err := Inspect(p); err == nil {
		t.Fatal("relative base accepted")
	}
	p.BaseDir = ""
	c, bad := resolve(t.Context(), p)
	if bad != nil || c.cfg.BearerToken != "managed-exclusive" {
		t.Fatal("wrong managed credential", bad)
	}
	req, _ := json.Marshal(p)
	reply, err := (&server{token: "test"}).Call(t.Context(), &pb.Request{Token: "test", Command: "inspect", Payload: string(req)})
	if err != nil || reply.Error != "" || strings.Contains(reply.Payload, "managed-exclusive") {
		t.Fatal("inspection disclosed config text")
	}
	dir := t.TempDir()
	writeTestSource(t, filepath.Join(dir, "token"), "from-file", 0400)
	p.BaseDir = dir
	p.ConfigText = localConfigText + "    tokenFile: token\n"
	c, bad = resolve(t.Context(), p)
	if bad != nil || c.cfg.BearerToken != "from-file" || c.cfg.BearerTokenFile != "" ||
		len(c.externalFiles) != 1 || c.externalFiles[0].path != filepath.Join(dir, "token") {
		t.Fatal("relative token path failed", bad)
	}
	files, _ := os.ReadDir(dir)
	if len(files) != 1 {
		t.Fatal("managed kubeconfig persisted unexpectedly")
	}
}

func TestManagedReferencesAndConsent(t *testing.T) {
	d := t.TempDir()
	text := strings.Replace(localConfigText, "server:", "certificate-authority: ca.pem\n    server:", 1) + `    exec:
      apiVersion: client.authentication.k8s.io/v1
      command: ./credential
      args: ["--test"]
      interactiveMode: Never
`
	p := Profile{File: "managed://copy", ConfigText: text}
	if _, err := Inspect(p); err == nil {
		t.Fatal("relative references without base")
	}
	p.BaseDir = d
	infos, err := Inspect(p)
	if err != nil || len(infos) != 2 || infos[0].Exec != filepath.Join(d, "credential") || infos[0].ExecDigest == "" {
		t.Fatal("missing resolved plugin", err)
	}
	actual := filepath.Join(d, "source")
	writeTestSource(t, actual, text, 0400)
	fileInfo, err := Inspect(Profile{File: actual})
	if err != nil || fileInfo[0].ExecDigest != infos[0].ExecDigest {
		t.Fatal("different consent for identical sources", err)
	}
	cfg, bad := loadProfile(p)
	if bad != nil || cfg.Clusters["local"].CertificateAuthority != filepath.Join(d, "ca.pem") {
		t.Fatal("wrong managed CA")
	}
	p.TrustExec = true
	p.ExecDigest = infos[0].ExecDigest
	p.BaseDir = t.TempDir()
	writeTestSource(t, filepath.Join(p.BaseDir, "ca.pem"), "test", 0400)
	if _, bad := resolve(t.Context(), p); bad == nil || bad.stage != "auth" || !strings.Contains(bad.message, "受信任") {
		t.Fatal("trust carried over to different base", bad)
	}
	p.BaseDir = ""
	p.ConfigText = strings.Replace(strings.Replace(text, "certificate-authority: ca.pem\n    ", "", 1), "./credential", "credential", 1)
	if _, err = Inspect(p); err != nil {
		t.Fatal("PATH-based plugin should be inspectable", err)
	}
	p.ConfigText = strings.Replace(p.ConfigText, "command: credential", "command: ./credential", 1)
	if _, err = Inspect(p); err == nil {
		t.Fatal("relative exec with no base allowed")
	}
}

func TestManagedCopyMatchesLegacySizeAndSurvivesRemoval(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "config")
	// Older file references allow 8 MiB. Preserve that capacity on import.
	const limit = 8 << 20
	body := localConfigText + "    token: imported-only\n#"
	text := body + strings.Repeat("a", limit-len(body))
	writeTestSource(t, path, text, 0400)
	found, err := discoverDirectory(t.Context(), dir)
	if err != nil || len(found) != 1 || found[0].Contexts != 2 {
		t.Fatal("valid legacy configuration not offered for import", err)
	}
	before, err := Inspect(Profile{File: path})
	if err != nil || len(before) != 2 {
		t.Fatal("legacy inspection failed", err)
	}
	if err := os.Remove(path); err != nil {
		t.Fatal(err)
	}
	for _, base := range []string{dir, ""} {
		p := Profile{File: "managed://copy", ConfigText: text, BaseDir: base}
		after, err := Inspect(p)
		if err != nil || !reflect.DeepEqual(before, after) {
			t.Fatal("file import and paste must preserve the same contexts", err)
		}
		resolved, bad := resolve(t.Context(), p)
		if bad != nil || resolved.cfg.BearerToken != "imported-only" {
			t.Fatal("standalone copy changed identity", bad)
		}
	}
}

func TestDiscoverClustersOneLevel(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	dir := filepath.Join(home, ".kube")
	path := func(name string) string { return filepath.Join(dir, name) }
	for _, folder := range []string{"cache", "clusters/cache", "clusters/deeper", "other"} {
		if err := os.MkdirAll(path(folder), 0700); err != nil {
			t.Fatal(err)
		}
	}
	src := localConfigText + "    token: fixture-only\n"
	for _, name := range []string{"config", "a.yaml", "clusters/config", "clusters/alpha", "clusters/zz", "clusters/.hidden", "clusters/http-cache", "clusters/cache/hidden", "clusters/deeper/nested", "cache/other", "other/item"} {
		writeTestSource(t, path(name), src, 0400)
	}
	writeTestSource(t, path("clusters/non-config"), "not a configuration", 0400)
	if err := syscall.Mkfifo(path("clusters/pipe"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink("alpha", path("clusters/link")); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink("../config", path("clusters/top")); err != nil {
		t.Fatal(err)
	}
	want := []configSource{{path("config"), 2}, {path("a.yaml"), 2}, {path("clusters/alpha"), 2}, {path("clusters/config"), 2}, {path("clusters/zz"), 2}}
	original, err := os.Stat(path("clusters/config"))
	if err != nil {
		t.Fatal(err)
	}
	for range 2 {
		got, err := discover(t.Context())
		if err != nil || !reflect.DeepEqual(got, want) {
			t.Fatal("incorrect nested discovery", got, err)
		}
	}
	after, err := os.Stat(path("clusters/config"))
	if err != nil || !os.SameFile(original, after) || original.Mode() != after.Mode() || !original.ModTime().Equal(after.ModTime()) {
		t.Fatal("discovery modified nested config")
	}
	if data, err := os.ReadFile(path("clusters/config")); err != nil || string(data) != src {
		t.Fatal("config overwritten")
	}
	if err := os.Rename(path("clusters"), path("moved")); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink("moved", path("clusters")); err != nil {
		t.Fatal(err)
	}
	if got, err := discover(t.Context()); err != nil || !reflect.DeepEqual(got, want[:2]) {
		t.Fatal("followed symlinked clusters directory", err)
	}
}

func TestDiscoverSharedCandidateLimit(t *testing.T) {
	dir := t.TempDir()
	child := filepath.Join(dir, "clusters")
	if err := os.Mkdir(child, 0700); err != nil {
		t.Fatal(err)
	}
	first := filepath.Join(dir, "config")
	writeTestSource(t, first, localConfigText, 0400)
	for i := range 260 {
		writeTestSource(t, filepath.Join(child, "source-"+strconv.Itoa(i)), localConfigText, 0400)
	}
	if got, err := discoverDirectory(t.Context(), dir); err != nil || len(got) != 256 || got[0].File != first {
		t.Fatal("candidate limit was not shared between directories", len(got), err)
	}
}

func TestFoundationEscapedJSON(t *testing.T) {
	const raw = `{"kind":"Config","apiVersion":"v1","clusters":[{"name":"lab","cluster":{"server":"https:\/\/lab.invalid"}}],"contexts":[{"name":"one","context":{"cluster":"lab","user":"u"}}],"users":[{"name":"u","user":{"tokenFile":"dir\/token"}}]}`
	if countContexts([]byte(raw)) != 1 {
		t.Fatal("JSON was not discovered")
	}
	d := t.TempDir()
	path := filepath.Join(d, "config")
	writeTestSource(t, path, raw, 0600)
	for _, p := range []Profile{{File: path}, {File: "managed://lab", BaseDir: d, ConfigText: raw}} {
		c, bad := loadProfile(p)
		if bad != nil || c.Clusters["lab"].Server != "https://lab.invalid" || c.AuthInfos["u"].TokenFile != filepath.Join(d, "dir", "token") {
			t.Fatal("escaped JSON server or relative token file", bad)
		}
	}
	for _, text := range []string{`{"s":"\\/"}`, `{"s":"\\\/"}`, `{"s":"\/"}`} {
		var original, result map[string]string
		if json.Unmarshal([]byte(text), &original) != nil || json.Unmarshal(kubeconfigBytes([]byte(text)), &result) != nil || !reflect.DeepEqual(original, result) {
			t.Fatal("escaped string meaning changed")
		}
	}
	source := "field: 'a\\/b'\n"
	if string(kubeconfigBytes([]byte(source))) != source {
		t.Fatal("YAML source modified")
	}
}
