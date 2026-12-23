package main

import (
	"bytes"
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"strings"
	"syscall"
	"testing"
	"time"

	configv1 "k8s.io/client-go/tools/clientcmd/api/v1"
)

type shellReply struct {
	Path, Error, Stage, Context, Namespace string
}

type shellContext struct {
	shellReply
	id, token, server, cluster string
	client                     *http.Client
}

func (c engineClient) shellCall(t *testing.T, command string, p obj, id string) shellReply {
	t.Helper()
	request := obj{"id": id}
	if p != nil {
		request["profile"] = p
	}
	result := c.call(t, command, request, 6*time.Second)
	var r shellReply
	if json.Unmarshal([]byte(result), &r) != nil {
		t.Fatal("invalid context reply")
	}
	return r
}

func shellID(n int) string { return fmt.Sprintf("90c74d46-0425-4e2f-b21d-%012d", n) }

// Validate a private file produced by this test's engine before handing its
// path to any client. Reject proxies, plugins, external files and non-loopback
// targets. Never log a kubeconfig, command output, or bearer.
func (c engineClient) openShell(t *testing.T, p obj, n int, namespace string) shellContext {
	t.Helper()
	id := shellID(n)
	r := c.shellCall(t, "openContext", p, id)
	if r.Error != "" || r.Stage != "" || r.Context != p["context"] || r.Namespace != namespace {
		t.Fatalf("openContext failed or wrong context/namespace (%s)", r.Stage)
	}
	if c.home == "" || filepath.Dir(filepath.Dir(r.Path)) != c.home || filepath.Base(r.Path) != "kubeconfig" {
		t.Fatal("context not inside test engine's private directory")
	}
	dir, e := os.Lstat(filepath.Dir(r.Path))
	file, err := os.Lstat(r.Path)
	if e != nil || !dir.IsDir() || dir.Mode().Perm() != 0700 || err != nil || !file.Mode().IsRegular() || file.Mode().Perm() != 0600 || file.Size() > 64<<10 {
		t.Fatal("unsafe temporary kubeconfig")
	}
	raw, err := os.ReadFile(r.Path)
	var cfg configv1.Config
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.DisallowUnknownFields()
	if err != nil || bytes.Contains(raw, []byte("synthetic-lab-token")) || dec.Decode(&cfg) != nil || dec.Decode(&struct{}{}) != io.EOF ||
		cfg.Kind != "Config" || cfg.APIVersion != "v1" || cfg.CurrentContext != r.Context ||
		len(cfg.AuthInfos) != 1 || len(cfg.Clusters) != 1 || len(cfg.Contexts) != 1 {
		t.Fatal("expected isolated v1 Config without original credentials")
	}
	user, cluster, entry := cfg.AuthInfos[0], cfg.Clusters[0], cfg.Contexts[0]
	token := user.AuthInfo.Token
	if len(token) < 32 || !reflect.DeepEqual(user.AuthInfo, configv1.AuthInfo{Token: token}) ||
		entry.Name != r.Context || entry.Context.Namespace != namespace || entry.Context.Cluster != cluster.Name || entry.Context.AuthInfo != user.Name {
		t.Fatal("unexpected local context identity")
	}
	info := cluster.Cluster
	endpoint, err := url.Parse(info.Server)
	roots := x509.NewCertPool()
	if err != nil || endpoint.Scheme != "https" || endpoint.Hostname() != "127.0.0.1" || endpoint.Port() == "" || info.Server != "https://"+endpoint.Host ||
		info.ProxyURL != "" || info.CertificateAuthority != "" || info.InsecureSkipTLSVerify || !roots.AppendCertsFromPEM(info.CertificateAuthorityData) {
		t.Fatal("expected a TLS loopback endpoint with inline CA and no proxy")
	}
	client := &http.Client{
		Timeout:       32 * time.Second,
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
		Transport:     &http.Transport{TLSClientConfig: &tls.Config{RootCAs: roots, MinVersion: tls.VersionTLS12, ServerName: info.TLSServerName}},
	}
	t.Cleanup(client.CloseIdleConnections)
	return shellContext{r, id, token, info.Server, strings.TrimSuffix(r.Context, "-lab"), client}
}

func (s shellContext) get(t *testing.T, path, token string, status int) io.ReadCloser {
	t.Helper()
	req, err := http.NewRequestWithContext(t.Context(), "GET", s.server+path, nil)
	if err != nil {
		t.Fatal("invalid test request")
	}
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	r, err := s.client.Do(req)
	if err != nil {
		t.Fatal("context HTTPS failed", err)
	}
	if r.StatusCode != status {
		r.Body.Close()
		t.Fatalf("expected HTTP %d, got %d", status, r.StatusCode)
	}
	t.Cleanup(func() { r.Body.Close() })
	return r.Body
}

type shellPod struct {
	Metadata struct{ Name, Namespace, UID string }
	Status   struct{ PodIP string }
}

func (s shellContext) verifyPods(t *testing.T, src io.Reader) {
	t.Helper()
	var list struct{ Items []shellPod }
	count := 0
	for i := range apps {
		if podNamespace(i) == s.Namespace {
			count++
		}
	}
	if json.NewDecoder(src).Decode(&list) != nil || len(list.Items) != count || count == 0 {
		t.Fatal("unexpected namespaced list")
	}
	for _, item := range list.Items {
		if item.Metadata.Namespace != s.Namespace || item.Metadata.UID != s.cluster+"-"+item.Metadata.Name ||
			!strings.HasPrefix(item.Status.PodIP, networkPrefix(s.cluster)+".") {
			t.Fatal("wrong cluster or namespace")
		}
	}
}

func (s shellContext) pods(t *testing.T) {
	t.Helper()
	body := s.get(t, "/api/v1/namespaces/"+s.Namespace+"/pods", s.token, 200)
	defer body.Close()
	s.verifyPods(t, body)
}

func (s shellContext) watched(t *testing.T, stream io.Reader) {
	t.Helper()
	var event struct {
		Type   string
		Object shellPod
	}
	if json.NewDecoder(stream).Decode(&event) != nil || event.Type != "MODIFIED" ||
		event.Object.Metadata.Name != podName(s.cluster, 0) || event.Object.Metadata.Namespace != "default" ||
		!strings.HasPrefix(event.Object.Status.PodIP, networkPrefix(s.cluster)+".") {
		t.Fatal("missing or wrong context watch event")
	}
}

func shellWatchStopped(t *testing.T, stream io.ReadCloser) {
	t.Helper()
	done := make(chan struct{})
	go func() { io.Copy(io.Discard, stream); close(done) }()
	select {
	case <-done:
	case <-time.After(2 * time.Second):
		stream.Close()
		t.Fatal("existing watch survived context teardown")
	}
}

// Optional CLI proof uses only an explicitly supplied native kubectl. Each
// invocation gets a new HOME, cache and TMPDIR. Never use the caller's PATH.
func (s shellContext) kubectl(t *testing.T, watch bool) {
	t.Helper()
	bin := os.Getenv("KH_KUBECTL")
	if bin == "" {
		return
	}
	if !filepath.IsAbs(bin) {
		t.Fatal("KH_KUBECTL must be an absolute path")
	}
	command := func(args ...string) (*exec.Cmd, context.CancelFunc) {
		home := t.TempDir()
		ctx, cancel := context.WithTimeout(t.Context(), 12*time.Second)
		base := []string{"--kubeconfig", s.Path, "--cache-dir", filepath.Join(home, "cache"), "--request-timeout=10s"}
		cmd := exec.CommandContext(ctx, bin, append(base, args...)...)
		cmd.Dir = home
		cmd.Env = []string{"PATH=/usr/bin:/bin", "HOME=" + home, "TMPDIR=" + home, "KUBECONFIG=" + s.Path, "NO_PROXY=*"}
		return cmd, cancel
	}
	run := func(args ...string) []byte {
		cmd, cancel := command(args...)
		defer cancel()
		out, err := cmd.Output()
		if err != nil {
			t.Fatalf("isolated kubectl %s failed (%v)", args[0], err)
		}
		return out
	}
	if strings.TrimSpace(string(run("config", "current-context"))) != s.Context ||
		string(run("config", "view", "--minify", "-o", "jsonpath={.contexts[0].context.namespace}")) != s.Namespace {
		t.Fatal("kubectl selected the wrong context or namespace")
	}
	s.verifyPods(t, bytes.NewReader(run("get", "pods", "-o", "json")))
	table := run("get", "pods")
	for i := range apps {
		if bytes.Contains(table, []byte(podName(s.cluster, i))) != (podNamespace(i) == s.Namespace) {
			t.Fatal("kubectl default table omitted a pod or showed another namespace")
		}
	}
	if watch {
		cmd, cancel := command("get", "pods", "--watch-only", "--output-watch-events", "-o", "json")
		defer cancel()
		out, err := cmd.StdoutPipe()
		if err != nil || cmd.Start() != nil {
			t.Fatal("isolated kubectl watch failed to start")
		}
		defer func() { cancel(); cmd.Wait() }()
		s.watched(t, out)
	}
	t.Logf("kubectl current-context=%s namespace=%s LIST, WATCH=%t", s.Context, s.Namespace, watch)
}

func (s shellContext) closed(t *testing.T) {
	t.Helper()
	s.client.CloseIdleConnections()
	deadline := time.Now().Add(3 * time.Second)
	for {
		_, err := os.Lstat(s.Path)
		_, dirErr := os.Lstat(filepath.Dir(s.Path))
		conn, dialErr := net.DialTimeout("tcp4", strings.TrimPrefix(s.server, "https://"), 150*time.Millisecond)
		if dialErr == nil {
			conn.Close()
		}
		if os.IsNotExist(err) && os.IsNotExist(dirErr) && errors.Is(dialErr, syscall.ECONNREFUSED) {
			return
		}
		if time.Now().After(deadline) {
			t.Fatal("temporary kubeconfig or loopback listener survived close")
		}
		time.Sleep(25 * time.Millisecond)
	}
}

func (s shellContext) close(t *testing.T, c engineClient) {
	t.Helper()
	if r := c.shellCall(t, "closeContext", nil, s.id); r.Error != "" || r.Stage != "" {
		t.Fatal("context close failed")
	}
	s.closed(t)
}

func TestEngineLocalContext(t *testing.T) {
	bin := os.Getenv("KH_ENGINE")
	if bin == "" {
		t.Skip("set KH_ENGINE for the isolated context test")
	}
	l, err := setup(t.TempDir(), 20, io.Discard)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(l.close)
	verifySource := checkJumpConfig(t, l.files.Kubeconfig)
	t.Cleanup(verifySource)
	c := startEngine(t, bin, l)
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	ssh := l.tunnelProfile("ctx-ssh")
	direct := obj{"id": "ctx-direct", "file": l.files.Kubeconfig, "context": "direct-lab", "demo": true}
	a, b := c.subscribe(t, ctx, ssh), c.subscribe(t, ctx, direct)
	verifySnapshot(t, a.wait(t, "online", 10*time.Second), "10.32.")
	verifySnapshot(t, b.wait(t, "online", 10*time.Second), "10.54.")
	l.waitSessions(t, 1)
	alpha, beta := c.openShell(t, ssh, 1, "default"), c.openShell(t, direct, 2, "default")
	if alpha.token == beta.token || alpha.server == beta.server {
		t.Fatal("contexts shared credentials or endpoint")
	}
	alpha.get(t, "/version", beta.token, 401).Close()
	beta.get(t, "/version", "", 401).Close()
	alpha.pods(t)
	beta.pods(t)
	verifySource()
	wa := alpha.get(t, "/api/v1/namespaces/default/pods?watch=true", alpha.token, 200)
	wb := beta.get(t, "/api/v1/namespaces/default/pods?watch=true", beta.token, 200)
	alpha.kubectl(t, true)
	beta.kubectl(t, true)
	alpha.watched(t, wa)
	beta.watched(t, wb)
	t.Log("both temporary contexts delivered namespaced LIST and live WATCH with distinct TLS listeners and credentials")
	alpha.close(t, c)
	shellWatchStopped(t, wa)
	beta.pods(t)
	next := c.openShell(t, ssh, 3, "default")
	next.get(t, "/version", alpha.token, 401).Close()
	next.pods(t)
	wc := next.get(t, "/api/v1/namespaces/default/pods?watch=true", next.token, 200)
	l.setMode(t, "ssh-down")
	a.wait(t, "retrying", 12*time.Second)
	next.closed(t)
	shellWatchStopped(t, wc)
	if r := c.shellCall(t, "openContext", ssh, shellID(4)); r.Path != "" || r.Error == "" {
		t.Fatal("offline context opened")
	}
	beta.pods(t)
	l.setMode(t, "normal")
	verifySnapshot(t, a.wait(t, "online", 15*time.Second), "10.32.")
	recovered := c.openShell(t, ssh, 5, "default")
	recovered.get(t, "/version", next.token, 401).Close()
	recovered.pods(t)
	recovered.close(t, c)
	beta.close(t, c)
	shellWatchStopped(t, wb)
	verifySource()
	t.Log("explicit close and SSH loss revoked files and listeners, direct stayed usable, reconnect required a fresh bearer")
	direct["namespace"] = "platform"
	c.subscribe(t, ctx, direct).wait(t, "online", 8*time.Second)
	scoped := c.openShell(t, direct, 6, "platform")
	scoped.pods(t)
	scoped.kubectl(t, false)
	// Exercise context inheritance and the empty namespace fallback using a
	// separate, fully synthetic source. Keep both source files unchanged.
	raw, err := os.ReadFile(l.files.Kubeconfig)
	var cfg configv1.Config
	if err != nil || json.Unmarshal(raw, &cfg) != nil || len(cfg.Contexts) != 2 {
		t.Fatal("invalid fixture")
	}
	cfg.Contexts[0].Context.Namespace = ""
	cfg.Contexts[1].Context.Namespace = "system"
	alternate := filepath.Join(l.files.Dir, "namespace-fixture")
	raw, err = json.Marshal(cfg)
	if err != nil || os.WriteFile(alternate, raw, 0600) != nil {
		t.Fatal("cannot prepare isolated namespace fixture")
	}
	t.Cleanup(checkJumpConfig(t, alternate))
	delete(direct, "namespace")
	direct["file"], ssh["file"] = alternate, alternate
	c.subscribe(t, ctx, direct).wait(t, "online", 8*time.Second)
	scoped.closed(t)
	inherited := c.openShell(t, direct, 7, "system")
	inherited.pods(t)
	inherited.kubectl(t, false)
	c.subscribe(t, ctx, ssh).wait(t, "online", 8*time.Second)
	fallback := c.openShell(t, ssh, 8, "default")
	fallback.pods(t)
	cancel()
	inherited.closed(t)
	fallback.closed(t)
	l.waitSessions(t, 0)
}
