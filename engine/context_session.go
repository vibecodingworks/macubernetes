package main

import (
	"context"
	"crypto/rand"
	"crypto/tls"
	"encoding/json"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"time"
	"unicode"

	"k8s.io/apimachinery/pkg/util/validation"
	kubeconfig "k8s.io/client-go/tools/clientcmd/api/v1"
)

type contextDefaults struct {
	name, namespace string
}

type contextResult struct {
	Path      string `json:"path"`
	Error     string `json:"error"`
	Stage     string `json:"stage"`
	Context   string `json:"context"`
	Namespace string `json:"namespace"`
}

type contextHandle struct {
	cancel context.CancelFunc
	done   chan struct{}
}

var contextUUID = regexp.MustCompile(`(?i)^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$`)

func (s *server) contextRPC(caller context.Context, command, data string) contextResult {
	var q struct {
		ID      string  `json:"id"`
		Profile Profile `json:"profile"`
	}
	if json.Unmarshal([]byte(data), &q) != nil || !contextUUID.MatchString(q.ID) {
		return contextResult{Stage: "config", Error: "本地终端请求无效。"}
	}
	if command == "closeContext" {
		s.mu.Lock()
		h := s.contexts[strings.ToLower(q.ID)]
		s.mu.Unlock()
		if h != nil {
			h.cancel()
			<-h.done
		}
		return contextResult{}
	}
	return s.openContext(caller, q.ID, q.Profile)
}

func (s *server) stopContexts() {
	s.mu.Lock()
	s.stopping = true
	var active []*contextHandle
	for _, h := range s.contexts {
		active = append(active, h)
	}
	s.mu.Unlock()
	for _, h := range active {
		h.cancel()
	}
	for _, h := range active {
		<-h.done
	}
}

// An open terminal borrows exactly one online generation. Never reload a
// profile, run an exec plugin, or reconstruct a route on a later connection.
func (s *server) openContext(caller context.Context, uuid string, profile Profile) contextResult {
	id := strings.ToLower(uuid)
	offline := contextResult{Stage: "session", Error: "集群连接已断开或切换，请重新打开本地终端。"}
	failed := contextResult{Stage: "session", Error: "无法创建隔离的本地终端配置。"}
	live := s.currentClient(profile)
	if live == nil || caller.Err() != nil {
		return offline
	}
	k := live.client
	if k == nil || k.http == nil || k.http.Transport == nil || !filepath.IsAbs(s.runtimeDir) {
		return failed
	}
	target := serverURL(k.base)
	if target == nil {
		return failed
	}
	name, ns := k.defaults.name, profile.Namespace
	if name == "" {
		name = profile.Context
	}
	if ns == "" {
		ns = k.defaults.namespace
	}
	if ns == "" {
		ns = "default"
	}
	if name == "" || len(name) > 1024 || strings.IndexFunc(name, unicode.IsControl) >= 0 || len(validation.IsDNS1123Label(ns)) != 0 {
		return contextResult{Stage: "config", Error: "当前 context 名称或默认命名空间无效。"}
	}
	ctx, cancel := context.WithCancel(live.lifetime)
	h := &contextHandle{cancel: cancel, done: make(chan struct{})}
	s.mu.Lock()
	if s.stopping || s.active[profile.ID].live != live || ctx.Err() != nil {
		s.mu.Unlock()
		cancel()
		return offline
	}
	if s.contexts == nil {
		s.contexts = make(map[string]*contextHandle)
	}
	if s.contexts[id] != nil || len(s.contexts) >= 16 {
		s.mu.Unlock()
		cancel()
		return contextResult{Stage: "session", Error: "本地终端标识重复或已达 16 个会话，请关闭部分终端后重试。"}
	}
	s.contexts[id] = h
	s.mu.Unlock()

	var httpd *http.Server
	var listener net.Listener
	var file *contextFile
	cleanup := func() {
		cancel()
		if httpd != nil {
			_ = httpd.Close()
		}
		if listener != nil {
			_ = listener.Close()
		}
		if file != nil {
			file.remove()
		}
		s.mu.Lock()
		delete(s.contexts, id)
		close(h.done)
		s.mu.Unlock()
	}
	started := false
	defer func() {
		if !started {
			cleanup()
		}
	}()
	cert, root, err := contextTLS()
	if err != nil {
		return failed
	}
	listener, err = net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		return failed
	}
	host := listener.Addr().String()
	token := rand.Text() + rand.Text()
	cfg := kubeconfig.Config{
		Kind: "Config", APIVersion: "v1", CurrentContext: name,
		Clusters:  []kubeconfig.NamedCluster{{Name: "local", Cluster: kubeconfig.Cluster{Server: "https://" + host, CertificateAuthorityData: root}}},
		AuthInfos: []kubeconfig.NamedAuthInfo{{Name: "session", AuthInfo: kubeconfig.AuthInfo{Token: token}}},
		Contexts:  []kubeconfig.NamedContext{{Name: name, Context: kubeconfig.Context{Cluster: "local", AuthInfo: "session", Namespace: ns}}},
	}
	raw, err := json.Marshal(cfg)
	if err != nil {
		return failed
	}
	file, err = newContextFile(s.runtimeDir, uuid, raw)
	if err != nil {
		return failed
	}
	httpd = &http.Server{
		Handler:           s.contextProxy(live, target, host, token),
		BaseContext:       func(net.Listener) context.Context { return ctx },
		ReadHeaderTimeout: 5 * time.Second, IdleTimeout: 30 * time.Second, MaxHeaderBytes: 64 << 10,
		ErrorLog: log.New(io.Discard, "", 0),
	}
	if ctx.Err() != nil || caller.Err() != nil || s.currentClient(profile) != live {
		return offline
	}
	tlsListener := tls.NewListener(&contextListener{Listener: listener, ctx: ctx}, &tls.Config{
		Certificates: []tls.Certificate{cert}, MinVersion: tls.VersionTLS12, NextProtos: []string{"http/1.1"},
	})
	started = true
	go func() { <-ctx.Done(); cleanup() }()
	go func() { _ = httpd.Serve(tlsListener); cancel() }()
	return contextResult{Path: file.path, Context: name, Namespace: ns}
}

type contextFile struct {
	path string
	root *os.Root
	home string
}

// Only the session's loopback CA and one-time endpoint credential are ever
// written. Anchor file operations to the opened directory, even if a child
// replaces its path or the kubeconfig with a symlink.
func newContextFile(base, uuid string, data []byte) (*contextFile, error) {
	dir, err := os.MkdirTemp(base, "context-")
	if err != nil {
		return nil, err
	}
	root, err := os.OpenRoot(dir)
	if err != nil {
		_ = os.Remove(dir)
		return nil, err
	}
	f := &contextFile{path: filepath.Join(dir, "kubeconfig"), root: root, home: "home-" + uuid}
	out, err := root.OpenFile("kubeconfig", os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
	if err == nil {
		_, err = out.Write(data)
		if closeErr := out.Close(); err == nil {
			err = closeErr
		}
	}
	if err != nil {
		f.remove()
		return nil, err
	}
	return f, nil
}

func (f *contextFile) remove() {
	_ = f.root.Remove("kubeconfig")
	// Swift creates this one private shell HOME, named with the exact
	// validated UUID of openContext. Never scan siblings or follow symlinks.
	_ = f.root.RemoveAll(f.home)
	dir := filepath.Dir(f.path)
	original, err := f.root.Stat(".")
	_ = f.root.Close()
	if current, e := os.Lstat(dir); e == nil && err == nil && os.SameFile(original, current) {
		_ = os.Remove(dir)
	}
}
