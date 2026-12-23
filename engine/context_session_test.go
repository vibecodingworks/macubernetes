package main

import (
	"bytes"
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"k8s.io/client-go/rest"
	"k8s.io/client-go/tools/clientcmd"
)

const (
	terminalTestID  = "12345678-abcd-4123-8290-000000000001"
	terminalTestID2 = "12345678-abcd-4123-8290-000000000002"
)

func contextFixture(t *testing.T, handler http.HandlerFunc) (*server, Profile, context.CancelFunc) {
	t.Helper()
	s, p, offline := resourceFixture(t, handler)
	s.runtimeDir = t.TempDir()
	t.Cleanup(s.stopContexts)
	live := s.currentClient(p)
	wrapped, err := rest.HTTPWrappersForConfig(&rest.Config{BearerToken: "synthetic-upstream"}, live.client.http.Transport)
	if err != nil {
		t.Fatal(err)
	}
	live.client.http.Transport = wrapped
	return s, p, offline
}

func contextCall(t *testing.T, s *server, cmd, id string, p Profile) contextResult {
	t.Helper()
	msg, err := s.Call(t.Context(), testRequest(t, cmd, map[string]any{"id": id, "profile": p}))
	var out contextResult
	var fields map[string]any
	if err != nil || msg.Error != "" || json.Unmarshal([]byte(msg.Payload), &out) != nil || json.Unmarshal([]byte(msg.Payload), &fields) != nil {
		t.Fatal("invalid context RPC")
	}
	for _, name := range []string{"path", "context", "namespace", "error", "stage"} {
		if _, ok := fields[name].(string); !ok {
			t.Fatal("missing", name)
		}
	}
	return out
}

type contextTestClient struct {
	path, base, auth string
	client           *http.Client
}

func openLocalContext(t *testing.T, s *server, p Profile, id string) contextTestClient {
	t.Helper()
	result := contextCall(t, s, "openContext", id, p)
	if result.Error != "" || result.Stage != "" || result.Context == "" || result.Namespace == "" {
		t.Fatal("open", result.Stage, result.Error)
	}
	dir := filepath.Dir(result.Path)
	if filepath.Dir(dir) != s.runtimeDir || !strings.HasPrefix(filepath.Base(dir), "context-") || filepath.Base(result.Path) != "kubeconfig" {
		t.Fatal("config escaped runtime directory")
	}
	for path, mode := range map[string]os.FileMode{dir: 0700, result.Path: 0600} {
		info, err := os.Lstat(path)
		if err != nil || info.Mode().Perm() != mode || info.Mode()&os.ModeSymlink != 0 {
			t.Fatal("wrong file permissions")
		}
	}
	data, err := os.ReadFile(result.Path)
	if err != nil || bytes.Contains(data, []byte("synthetic-upstream")) || bytes.Contains(data, []byte("example.invalid")) || bytes.Contains(data, []byte("PRIVATE KEY")) {
		t.Fatal("source identity exposed")
	}
	cfg, err := clientcmd.Load(data)
	if err != nil || len(cfg.Contexts) != 1 || len(cfg.Clusters) != 1 || len(cfg.AuthInfos) != 1 || cfg.CurrentContext != result.Context {
		t.Fatal("invalid kubeconfig")
	}
	c := cfg.Contexts[result.Context]
	if c == nil || c.Namespace != result.Namespace {
		t.Fatal("context defaults mismatch")
	}
	a, b := cfg.AuthInfos[c.AuthInfo], cfg.Clusters[c.Cluster]
	pool := x509.NewCertPool()
	if a == nil || b == nil || len(a.Token) < 32 || a.Exec != nil || a.TokenFile != "" || b.InsecureSkipTLSVerify || !strings.HasPrefix(b.Server, "https://127.0.0.1:") || !pool.AppendCertsFromPEM(b.CertificateAuthorityData) {
		t.Fatal("unexpected local auth material")
	}
	client := &http.Client{Transport: &http.Transport{TLSClientConfig: &tls.Config{RootCAs: pool}}, Timeout: 5 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	t.Cleanup(client.CloseIdleConnections)
	return contextTestClient{result.Path, b.Server, "Bearer " + a.Token, client}
}

func (c contextTestClient) request(t *testing.T, path string) *http.Request {
	t.Helper()
	r, err := http.NewRequestWithContext(t.Context(), "GET", c.base+path, nil)
	if err != nil {
		t.Fatal(err)
	}
	r.Header.Set("Authorization", c.auth)
	return r
}
func (c contextTestClient) expect(t *testing.T, r *http.Request, status int) *http.Response {
	t.Helper()
	resp, err := c.client.Do(r)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { resp.Body.Close() })
	if resp.StatusCode != status {
		t.Fatal(resp.StatusCode, status)
	}
	return resp
}

func TestContextCredentialIsolation(t *testing.T) {
	var hits atomic.Int32
	s, p, _ := contextFixture(t, func(w http.ResponseWriter, r *http.Request) {
		hits.Add(1)
		host := r.Context().Value(http.LocalAddrContextKey).(net.Addr).String()
		if r.Host != host || r.Header.Get("Authorization") != "Bearer synthetic-upstream" || len(r.Header.Values("Authorization")) != 1 {
			t.Error("wrong upstream route or credentials")
		}
		for _, key := range []string{"Proxy-Authorization", "Cookie", "X-Remote-User", "X-Remote-Group", "Forwarded", "X-Forwarded-For", "X-Forwarded-Host"} {
			if r.Header.Get(key) != "" {
				t.Error("forwarded local header", key)
			}
		}
		switch r.URL.Path {
		case "/prefix/api/v1/pods":
			if r.URL.Query().Get("labelSelector") != "a=b" {
				t.Error("lost selector")
			}
			w.Header().Set("Set-Cookie", "untrusted")
			io.WriteString(w, "ok")
		case "/prefix/redirect":
			http.Redirect(w, r, "https://outside.invalid", 307)
		default:
			t.Error("unexpected path")
			http.NotFound(w, r)
		}
	})
	c := openLocalContext(t, s, p, terminalTestID)
	if hits.Load() != 0 {
		t.Fatal("open contacted upstream")
	}
	r := c.request(t, "/api/v1/pods?labelSelector=a%3Db")
	for _, key := range []string{"Proxy-Authorization", "Cookie", "X-Remote-User", "X-Remote-Group", "Forwarded", "X-Forwarded-For", "X-Forwarded-Host"} {
		r.Header.Set(key, "untrusted")
	}
	resp := c.expect(t, r, 200)
	if resp.Header.Get("Set-Cookie") != "" {
		t.Fatal("upstream cookies exposed")
	}
	body, _ := io.ReadAll(resp.Body)
	if string(body) != "ok" {
		t.Fatal("missing reply")
	}
	resp = c.expect(t, c.request(t, "/redirect"), 502)
	if resp.Header.Get("Location") != "" {
		t.Fatal("redirect escaped")
	}
	for _, edit := range []func(*http.Request){
		func(r *http.Request) { r.Host = "outside.invalid" },
		func(r *http.Request) { r.Header.Del("Authorization") },
		func(r *http.Request) { r.Header.Set("Authorization", "Bearer invalid") },
		func(r *http.Request) { r.Header.Add("Authorization", c.auth) },
	} {
		r := c.request(t, "/api/v1/pods")
		edit(r)
		c.expect(t, r, 401)
	}
	for _, path := range []string{"/../admin", "/a/./b", "/%2e%2e/admin", "/a%2fb", "/%252e%252e/", "//outside.invalid/", "/a\\b", "//"} {
		c.expect(t, c.request(t, path), 400)
	}
	for _, h := range []string{"Impersonate-User", "Upgrade", "Sec-WebSocket-Protocol"} {
		r := c.request(t, "/version")
		r.Header.Set(h, "base64url.bearer.authorization.k8s.io.invalid")
		c.expect(t, r, 400)
	}
	if hits.Load() != 2 {
		t.Fatal("a rejected request reached the upstream")
	}
}

func TestContextLifecycle(t *testing.T) {
	s, p, offline := contextFixture(t, func(w http.ResponseWriter, r *http.Request) { io.WriteString(w, "ok") })
	for _, bad := range []string{"", "../", "not-a-uuid"} {
		if contextCall(t, s, "openContext", bad, p).Stage != "config" {
			t.Fatal("accepted bad ID")
		}
	}
	stale := p
	stale.Host = "different.invalid"
	if contextCall(t, s, "openContext", terminalTestID, stale).Stage != "session" {
		t.Fatal("accepted different profile")
	}
	a := openLocalContext(t, s, p, terminalTestID)
	if contextCall(t, s, "openContext", strings.ToUpper(terminalTestID), p).Stage != "session" {
		t.Fatal("duplicate ID")
	}
	b := openLocalContext(t, s, p, terminalTestID2)
	if a.auth == b.auth || a.path == b.path || a.base == b.base {
		t.Fatal("shared local context credentials")
	}
	request := b.request(t, "/version")
	request.Header.Set("Authorization", a.auth)
	b.expect(t, request, 401)
	if got, err := a.client.Do(b.request(t, "/version")); err == nil {
		got.Body.Close()
		t.Fatal("session CA trusted another port")
	}
	for range 2 {
		if got := contextCall(t, s, "closeContext", strings.ToUpper(terminalTestID), Profile{}); got != (contextResult{}) {
			t.Fatal("non-idempotent close")
		}
	}
	assertContextClosed(t, a)
	b.expect(t, b.request(t, "/version"), 200)
	old := s.currentClient(p)
	s.mu.Lock()
	s.active[p.ID] = subscription{generation: 2, live: &activeClient{profile: p, lifetime: t.Context(), client: old.client}}
	s.mu.Unlock()
	b.expect(t, b.request(t, "/version"), 503)
	offline()
	assertContextClosed(t, b)
	c := openLocalContext(t, s, p, terminalTestID2)
	if c.auth == b.auth {
		t.Fatal("renewed old credentials")
	}
	s.stopContexts()
	assertContextClosed(t, c)
	if contextCall(t, s, "openContext", terminalTestID, p).Stage != "session" {
		t.Fatal("started during shutdown")
	}
}

func assertContextClosed(t *testing.T, c contextTestClient) {
	t.Helper()
	expiry := time.Now().Add(2 * time.Second)
	for {
		_, err := os.Stat(filepath.Dir(c.path))
		if os.IsNotExist(err) {
			break
		}
		if time.Now().After(expiry) {
			t.Fatal("left temporary files")
		}
		time.Sleep(5 * time.Millisecond)
	}
	u, _ := url.Parse(c.base)
	if conn, err := net.DialTimeout("tcp", u.Host, 200*time.Millisecond); err == nil {
		conn.Close()
		t.Fatal("listener still active")
	}
}

func TestContextDefaults(t *testing.T) {
	src := "apiVersion: v1\nkind: Config\nclusters:\n- name: one\n  cluster:\n    server: https://example.invalid\ncontexts:\n- name: selected-source\n  context:\n    cluster: one\n    namespace: from-config\ncurrent-context: selected-source\n"
	resolved, bad := resolve(t.Context(), Profile{File: "managed://fixture", ConfigText: src})
	if bad != nil || resolved.defaults.name != "selected-source" || resolved.defaults.namespace != "from-config" {
		t.Fatal("did not retain source context")
	}
	for i, tc := range []struct{ profile, source, want string }{
		{"", "from-config", "from-config"}, {"override", "from-config", "override"}, {"", "", "default"},
	} {
		s, p, _ := contextFixture(t, func(http.ResponseWriter, *http.Request) { t.Error("unexpected API request") })
		live := s.currentClient(p)
		p.Context = ""
		p.Namespace = tc.profile
		live.profile = p
		live.client.defaults = contextDefaults{resolved.defaults.name, tc.source}
		result := contextCall(t, s, "openContext", fmt.Sprintf("12345678-abcd-4123-8290-%012d", i), p)
		if result.Context != "selected-source" || result.Namespace != tc.want {
			t.Fatal("did not retain namespace", result.Stage)
		}
	}
}

func TestContextPrivateHome(t *testing.T) {
	for _, scenario := range []string{"close", "offline", "home-symlink", "unrelated", "renamed-directory"} {
		t.Run(scenario, func(t *testing.T) {
			s, p, offline := contextFixture(t, func(http.ResponseWriter, *http.Request) { t.Error("unexpected request") })
			id := strings.ToUpper(terminalTestID)
			c := openLocalContext(t, s, p, id)
			dir := filepath.Dir(c.path)
			outside := t.TempDir()
			sentinel := filepath.Join(outside, "kubeconfig")
			if err := os.WriteFile(sentinel, []byte("unrelated"), 0600); err != nil {
				t.Fatal(err)
			}
			home := filepath.Join(dir, "home-"+id)
			if scenario == "home-symlink" {
				if err := os.Symlink(outside, home); err != nil {
					t.Fatal(err)
				}
			} else {
				if err := os.MkdirAll(filepath.Join(home, ".kube", "cache"), 0700); err != nil {
					t.Fatal(err)
				}
				if err := os.Symlink(outside, filepath.Join(home, ".kube", "external")); err != nil {
					t.Fatal(err)
				}
			}
			sibling := filepath.Join(dir, "home-"+terminalTestID2)
			if scenario == "unrelated" {
				if err := os.Mkdir(sibling, 0700); err != nil {
					t.Fatal(err)
				}
			}
			if scenario == "renamed-directory" {
				if err := os.Rename(dir, dir+"-renamed"); err != nil {
					t.Fatal(err)
				}
				if err := os.Symlink(outside, dir); err != nil {
					t.Fatal(err)
				}
			}
			if scenario == "offline" {
				offline()
			} else {
				contextCall(t, s, "closeContext", id, Profile{})
			}
			switch scenario {
			case "unrelated":
				if _, err := os.Stat(sibling); err != nil {
					t.Fatal("unrelated home removed")
				}
				if _, err := os.Stat(home); !os.IsNotExist(err) {
					t.Fatal("terminal home remains")
				}
			case "renamed-directory":
				if _, err := os.Stat(filepath.Join(dir+"-renamed", "kubeconfig")); !os.IsNotExist(err) {
					t.Fatal("configuration not removed through directory handle")
				}
			default:
				assertContextClosed(t, c)
			}
			if got, err := os.ReadFile(sentinel); err != nil || string(got) != "unrelated" {
				t.Fatal("followed a symlink outside terminal")
			}
		})
	}
}

func TestContextLiveStreams(t *testing.T) {
	for _, kind := range []string{"watch", "SPDY/3.1", "websocket"} {
		t.Run(kind, func(t *testing.T) {
			ended := make(chan struct{})
			s, p, offline := contextFixture(t, func(w http.ResponseWriter, r *http.Request) {
				defer close(ended)
				if r.Header.Get("Authorization") != "Bearer synthetic-upstream" {
					t.Error("missing active auth")
				}
				if kind == "watch" {
					io.WriteString(w, "event\n")
					w.(http.Flusher).Flush()
					<-r.Context().Done()
					return
				}
				if r.Header.Get("Upgrade") != kind || r.Header.Get("X-Stream-Protocol-Version") != "v4.channel.k8s.io" {
					t.Error("lost upgrade headers")
				}
				conn, rw, err := w.(http.Hijacker).Hijack()
				if err != nil {
					t.Error(err)
					return
				}
				defer conn.Close()
				conn.SetDeadline(time.Now().Add(4 * time.Second))
				fmt.Fprintf(rw, "HTTP/1.1 101 Switching Protocols\r\nUpgrade: %s\r\nConnection: Upgrade\r\n\r\nevent\n", kind)
				rw.Flush()
				_, _ = io.Copy(io.Discard, rw)
			})
			c := openLocalContext(t, s, p, terminalTestID)
			r := c.request(t, "/api/v1/pods?watch=true")
			code := 200
			if kind != "watch" {
				r = c.request(t, "/api/v1/namespaces/test/pods/demo/exec")
				r.Header.Set("Connection", "Upgrade")
				r.Header.Set("Upgrade", kind)
				r.Header.Set("X-Stream-Protocol-Version", "v4.channel.k8s.io")
				code = 101
			}
			reply := c.expect(t, r, code)
			buf := make([]byte, len("event\n"))
			if _, err := io.ReadFull(reply.Body, buf); err != nil || string(buf) != "event\n" {
				t.Fatal("did not stream immediately", err)
			}
			offline()
			assertContextClosed(t, c)
			select {
			case <-ended:
			case <-time.After(2 * time.Second):
				t.Fatal("upstream stream left open")
			}
			if _, err := reply.Body.Read(buf); err == nil {
				t.Fatal("local stream left open")
			}
		})
	}
}
