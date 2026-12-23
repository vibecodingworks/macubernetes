package main

import (
	"bytes"
	"context"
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
