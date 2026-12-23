package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestExecTrust(t *testing.T) {
	dir := t.TempDir()
	p := Profile{File: filepath.Join(dir, "config"), Context: "test"}
	mark := filepath.Join(dir, "invoked")
	script := filepath.Join(dir, "fake-auth")
	source := "#!/bin/sh\nprintf '%s' \"$KUBERNETES_EXEC_INFO\" > \"$MARK\"\nprintf '%s' '{\"apiVersion\":\"client.authentication.k8s.io/v1\",\"kind\":\"ExecCredential\",\"status\":{\"token\":\"fake-bearer\"}}'\n"
	if err := os.WriteFile(script, []byte(source), 0700); err != nil {
		t.Fatal(err)
	}
	data := []byte(fmt.Sprintf(`apiVersion: v1
kind: Config
current-context: test
clusters:
- name: test
  cluster:
    server: https://unroutable.invalid/prefix
contexts:
- name: test
  context:
    cluster: test
    user: local
users:
- name: local
  user:
    exec:
      apiVersion: client.authentication.k8s.io/v1
      command: ./fake-auth
      args: ["local-test"]
      provideClusterInfo: true
      interactiveMode: Never
      env:
      - name: MARK
        value: %q
`, mark))
	write := func(b []byte) {
		if e := os.WriteFile(p.File, b, 0600); e != nil {
			t.Fatal(e)
		}
	}
	write(data)
	infos, err := Inspect(p)
	if err != nil || len(infos) != 1 || infos[0].Exec != script || len(infos[0].ExecDigest) < 32 {
		t.Fatalf("bad preview: %v %v", infos, err)
	}
	trustDenied := func() {
		t.Helper()
		_, problem := resolve(context.Background(), p)
		if problem == nil || problem.stage != "auth" {
			t.Fatal("unexpected execution permission")
		}
		if _, err := os.Stat(mark); !os.IsNotExist(err) {
			t.Fatal("unexpected plugin invocation")
		}
	}
	trustDenied()
	p.TrustExec = true
	trustDenied()
	p.ExecDigest = infos[0].ExecDigest
	write(bytes.Replace(data, []byte("local-test"), []byte("changed"), 1))
	trustDenied()
	write(bytes.Replace(data, []byte("unroutable.invalid"), []byte("other.invalid"), 1))
	trustDenied()
	write(data)
	c, bad := resolve(context.Background(), p)
	if bad != nil {
		t.Fatal(bad)
	}
	if c.cfg.BearerToken != "fake-bearer" || c.cfg.ExecProvider != nil {
		t.Fatal("unexpected credential")
	}
	if ctx, err := os.ReadFile(mark); err != nil || !strings.Contains(string(ctx), `"interactive":false`) {
		t.Fatal("missing exec input")
	}
	if same, _ := os.ReadFile(p.File); !bytes.Equal(data, same) {
		t.Fatal("modified kubeconfig")
	}
	if err := os.WriteFile(script, []byte("#!/bin/sh\nsleep 30\n"), 0700); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 150*time.Millisecond)
	defer cancel()
	start := time.Now()
	if _, bad := resolve(ctx, p); bad == nil || time.Since(start) > 2*time.Second {
		t.Fatal("exec ignored cancellation")
	}
}

func TestSSHOptions(t *testing.T) {
	api, _ := url.Parse("https://[::1]:6443")
	for _, p := range []Profile{{Host: "-oProxyCommand=x"}, {Host: "host", Target: "api:secret"}, {Host: "test", Port: "0"}, {Host: "user@bastion", User: "other"}, {Host: "ok", User: "$(bad)"}} {
		if _, _, _, bad := sshOptions(p, api); bad == nil {
			t.Errorf("accepted unsafe option %#v", p)
		}
	}
	opts, h, target, bad := sshOptions(Profile{Host: "ops@jump"}, api)
	if bad != nil || h != "jump" || target != "[::1]:6443" || !strings.Contains(strings.Join(opts, " "), "-l ops") {
		t.Fatalf("alias, IPv6 handling: %v %s %s %v", opts, h, target, bad)
	}
	_, _, target, bad = sshOptions(Profile{Host: "jump", Target: "api.internal:443"}, api)
	if bad != nil || target != "api.internal:443" {
		t.Fatal("explicit target")
	}
}

func TestValidateURL(t *testing.T) {
	for _, bad := range []string{"http://remote", "https://name:secret@host", "https://test:65536", "https://host/path?token=bad", "//api", "https:///"} {
		if serverURL(bad) != nil {
			t.Error("accepted URL with user info, query or invalid destination")
		}
	}
}

func TestExplicitContextIdentity(t *testing.T) {
	const config = `apiVersion: v1
kind: Config
clusters:
- name: pinned
  cluster: {server: https://pinned.invalid}
- name: other
  cluster: {server: https://other.invalid}
contexts:
- name: pinned
  context: {cluster: pinned}
current-context: pinned
`
	// These are valid map keys in the client-go decoder. An empty name must
	// never appear in a picker and resolve to another cluster via current-context.
	const invalid = `- name: ""
  context: {cluster: other}
- name: "   "
  context: {cluster: other}
`
	p := Profile{ID: "fixture", File: "managed://fixture", ConfigText: strings.Replace(config, "current-context:", invalid+"current-context:", 1)}
	infos, err := Inspect(p)
	if err != nil || len(infos) != 1 || infos[0].Name != "pinned" || infos[0].Server != "https://pinned.invalid" {
		t.Fatal("inspection offered a context without an explicit name", err)
	}
	p.Context = infos[0].Name
	target, bad := resolve(t.Context(), p)
	if bad != nil || target.defaults.name != p.Context || target.url.String() != infos[0].Server {
		t.Fatal("inspection and resolution disagree", bad)
	}
	for _, name := range []string{"", "   ", "missing"} {
		p.Context = name
		if _, bad := resolve(t.Context(), p); bad == nil || bad.stage != "config" {
			t.Fatal("unexpected fallback to a different context")
		}
	}
	p.Context, p.ID = "", ""
	if _, bad := resolve(t.Context(), p); bad == nil || bad.stage != "config" {
		t.Fatal("ambiguous empty name resolved to current-context")
	}
	p.ConfigText = config
	if _, bad := resolve(t.Context(), p); bad != nil {
		t.Fatal("anonymous caller lost the source default", bad)
	}
	p.ID = "fixture"
	if _, bad := resolve(t.Context(), p); bad == nil || bad.stage != "config" {
		t.Fatal("stored profile requires an explicit context")
	}
}

func TestBlankContextReferences(t *testing.T) {
	const source = `apiVersion: v1
kind: Config
current-context: selected
clusters:
- name: public
  cluster: {server: https://public.invalid}
- name: %q
  cluster: {server: https://other.invalid}
users:
- name: %q
  user: {token: fixture-canary}
- name: named
  user: {token: fixture-named}
contexts:
- name: selected
  context: {%s}
- name: valid
  context: {cluster: public, user: named}
`
	for _, tc := range []struct {
		label, key, reference, stage string
	}{
		{"omitted-user", "", "cluster: public", "auth"},
		{"empty-user", "", `cluster: public, user: ""`, "auth"},
		{"spaces-user", "  ", `cluster: public, user: "  "`, "auth"},
		{"omitted-cluster", "", "user: named", "config"},
		{"spaces-cluster", "  ", `cluster: "  ", user: named`, "config"},
		{"anonymous", "other", "cluster: public", ""},
	} {
		t.Run(tc.label, func(t *testing.T) {
			p := Profile{ID: "fixture", File: "managed://fixture", Context: "selected",
				ConfigText: fmt.Sprintf(source, tc.key, tc.key, tc.reference)}
			infos, err := Inspect(p)
			if err != nil || len(infos) != 2 || infos[0].Name != p.Context || infos[1].Issue != "" {
				t.Fatal("inspection of unrelated named context failed", err)
			}
			target, bad := resolve(t.Context(), p)
			if tc.stage == "" {
				if infos[0].Issue != "" || bad != nil || target == nil || target.cfg.BearerToken != "" {
					t.Fatal("anonymous access did not remain anonymous")
				}
			} else {
				if infos[0].Issue == "" || strings.Contains(infos[0].Issue, "fixture-canary") {
					t.Error("inspection must report a sanitized error for ambiguous references")
				}
				if target != nil || bad == nil || !bad.fatal || bad.stage != tc.stage {
					t.Error("ambiguous reference must be blocked before authentication")
				}
			}
			p.Context = "valid"
			if other, bad := resolve(t.Context(), p); bad != nil || other.cfg.BearerToken != "fixture-named" {
				t.Fatal("explicitly named user in the same file should still work")
			}
		})
	}
}

func TestInspectOffline(t *testing.T) {
	// The first context alphabetically is healthy. An invalid current one
	// must still be shown first, with its own error instead of a silent switch.
	const source = `apiVersion: v1
kind: Config
current-context: selected
clusters:
- name: first
  cluster: {server: https://first.invalid}
- name: selected
  cluster:
    server: https://selected.invalid
    %s
contexts:
- name: first
  context: {cluster: first}
- name: selected
  context: {cluster: selected, user: example}
users:
- name: example
  user:
    %s
`
	const proxy = "proxy-url: https://name:fixture-canary@proxy.invalid:8080"
	const plugin = `exec:
      apiVersion: client.authentication.k8s.io/v1
      command: /missing/fake-auth
      args: [fixture-canary]
      interactiveMode: Never`
	for _, tc := range []struct {
		label, cluster, user, issue string
	}{
		{"anonymous-alternative", "", "token: fixture-canary", ""},
		{"tls", "insecure-skip-tls-verify: true", "", "insecure-skip-tls-verify"},
		{"invalid-ca", "certificate-authority-data: YWJj", "", "CA"},
		{"multiple-cas", "certificate-authority-data: YWJj\n    certificate-authority: /missing/ca", "", "CA"},
		{"missing-key", "", "client-certificate: /missing/cert", "私钥"},
		{"invalid-pair", "", "client-certificate-data: YWJj\n    client-key-data: YWJj", "私钥"},
		{"conflicting-auth", "", "token: fixture-canary\n    username: example", "令牌"},
		{"legacy", "", "auth-provider: {name: old}", "auth-provider"},
		{"proxy", proxy, "", ""},
		{"invalid-proxy", "proxy-url: ftp://fixture-canary.invalid", "", "proxy-url"},
		{"plugin", "certificate-authority: /missing/ca", plugin, ""},
		{"interactive", "", strings.Replace(plugin, "Never", "Always", 1), "插件"},
	} {
		t.Run(tc.label, func(t *testing.T) {
			p := Profile{File: "managed://fixture", Context: "selected", ConfigText: fmt.Sprintf(source, tc.cluster, tc.user)}
			infos, err := Inspect(p)
			if err != nil || len(infos) != 2 || infos[0].Name != p.Context || infos[0].NeedsSelection || infos[1].Issue != "" {
				t.Fatal("lost selected context or affected another one", err)
			}
			selected := infos[0]
			if (tc.issue == "") != (selected.Issue == "") || !strings.Contains(selected.Issue, tc.issue) || selected.OptionsIssue != "" {
				t.Fatal("unexpected offline verdict", selected.Issue, selected.OptionsIssue)
			}
			if selected.HasProxy != strings.HasPrefix(tc.cluster, "proxy-url:") {
				t.Fatal("missing proxy indicator")
			}
			if data, err := json.Marshal(infos); err != nil || bytes.Contains(data, []byte("fixture-canary")) {
				t.Fatal("inspection exposed credentials, proxy URL or plugin arguments")
			}
		})
	}
	valid := fmt.Sprintf(source, "certificate-authority: /missing/ca", plugin)
	for _, tc := range []struct{ old, replacement, issue string }{
		{"user: example", "user: missing", "用户"},
		{"cluster: selected", "cluster: missing", "集群"},
		{"https://selected.invalid", "http://selected.invalid", "HTTPS"},
		{"current-context: selected", "current-context: missing", ""},
	} {
		p := Profile{File: "managed://fixture", Context: "selected", ConfigText: strings.Replace(valid, tc.old, tc.replacement, 1)}
		infos, err := Inspect(p)
		if err != nil || len(infos) != 2 || infos[0].NeedsSelection != (tc.issue == "") || !strings.Contains(infos[0].Issue, tc.issue) {
			t.Fatal("missing context or reference was silently replaced", tc.issue)
		}
	}
	for _, tc := range []struct {
		p     Profile
		issue string
	}{
		{Profile{TLSName: "bad name"}, "TLS"},
		{Profile{Namespace: "INVALID"}, "命名空间"},
		{Profile{SSH: true, Host: "alias", Port: "0"}, "SSH"},
		{Profile{SSH: true, Host: "alias", Target: "host:bad"}, "目标"},
		{Profile{SSH: true, Host: "alias", Key: "/missing/key", Target: "[::1]:443"}, ""},
		{Profile{SSH: true, Host: "alias", ConfigText: fmt.Sprintf(source, proxy, "")}, "proxy-url"},
	} {
		p := tc.p
		p.File, p.Context = "managed://fixture", "selected"
		if p.ConfigText == "" {
			p.ConfigText = valid
		}
		infos, err := Inspect(p)
		if err != nil || len(infos) != 2 || infos[0].Issue != "" || infos[1].OptionsIssue != "" ||
			(tc.issue == "") != (infos[0].OptionsIssue == "") || !strings.Contains(infos[0].OptionsIssue, tc.issue) {
			t.Fatal("incorrect selected profile verdict", tc.issue, err)
		}
	}
}
