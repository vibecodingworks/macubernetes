// Macubernetes's test-only lab. All listeners and outbound connections use
// literal loopback addresses; no user kubeconfig, private key, or sshd is used.
package main

import (
	"bufio"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"flag"
	"fmt"
	"io"
	"log"
	"math/big"
	"net"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"golang.org/x/crypto/ssh"
)

const apiName = "api.macubernetes.invalid"

type fileInfo struct {
	Dir        string `json:"dir"`
	Kubeconfig string `json:"kubeconfig"`
	SSHConfig  string `json:"ssh_config"`
	Identity   string `json:"identity"`
	KnownHosts string `json:"known_hosts"`
	SSHPort    int    `json:"ssh_port"`
	Mode       string `json:"mode"`
}

type lab struct {
	files        fileInfo
	start        time.Time
	mode         atomic.Value
	replaced     atomic.Value
	secretGets   atomic.Int64
	logFollowers atomic.Int32
	opaque       opaqueStore
	workloads    workloadStore
	n            int
	log          *log.Logger
	mu           sync.Mutex
	sessions     map[net.Conn]struct{}
	nodeShells   map[string]*labNodeShellPod
	gateway      string
	listeners    []net.Listener
	servers      []*http.Server
	cancel       context.CancelFunc
}

func (l *lab) close() {
	l.cancel()
	for _, ln := range l.listeners {
		ln.Close()
	}
	for _, s := range l.servers {
		s.Close()
	}
	l.killSSH()
	os.RemoveAll(l.files.Dir)
}

func (l *lab) killSSH() {
	l.mu.Lock()
	defer l.mu.Unlock()
	for c := range l.sessions {
		c.Close()
	}
}

func (l *lab) modeFor(cluster string) string {
	if cluster == "direct" {
		return "normal"
	}
	return l.mode.Load().(string)
}

func (l *lab) switchMode(mode string) {
	switch mode {
	case "normal", "ssh-down", "blackhole", "api-down", "target-down", "forbidden", "nodes-forbidden", "namespaces-forbidden", "unauthorized", "gone",
		"catalog-forbidden", "catalog-deployment-scoped-list", "document-unauthorized", "document-forbidden",
		"logs-forbidden", "logs-eof", "logs-transient", "logs-deleted", "replaced-during-log", "large-log", "streams-forbidden", "node-shell-forbidden",
		"custom-list-forbidden", "custom-get-forbidden", "custom-crd-replaced",
		"replaced-before-stream", "replaced-during-stream", "metrics-unavailable", "metrics-forbidden",
		"secrets-forbidden", "reveal-forbidden", "reveal-replaced", "secrets-no-metadata",
		"secret-immutable", "secret-owned", "secret-protected", "secret-nonopaque", "secret-helm",
		"secret-managed", "secret-finalizer", "secret-mutated", "secret-postflight-unauthorized",
		"write-forbidden", "write-invalid", "write-conflict", "write-missing", "write-unknown", "write-stale":
	default:
		return
	}
	if mode == l.modeFor("tunnel") {
		return
	}
	l.replaced.Store("")
	l.opaque.denyNamespace.Store(nil)
	l.mode.Store(mode)
	l.log.Printf("tunnel mode %s", mode)
	if mode == "ssh-down" {
		l.killSSH()
	}
}

// File polling is for the command-line fixture. The app sends control lines
// directly on stdin so there is no polling or disk IO while it is idle.
func (l *lab) control(ctx context.Context) {
	t := time.NewTicker(200 * time.Millisecond)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
			if data, err := os.ReadFile(l.files.Mode); err == nil {
				l.switchMode(strings.TrimSpace(string(data)))
			}
		}
	}
}

func setup(root string, n int, logWriter io.Writer) (*lab, error) {
	if n < 1 || n > 10000 {
		return nil, fmt.Errorf("pod count must be in 1...10000")
	}
	root, err := filepath.Abs(root)
	if err != nil {
		return nil, err
	}
	dir, err := os.MkdirTemp(root, "macubernetes-lab-")
	if err != nil {
		return nil, err
	}
	ctx, cancel := context.WithCancel(context.Background())
	l := &lab{start: time.Now().UTC().Truncate(time.Second), n: n, cancel: cancel, sessions: make(map[net.Conn]struct{}), log: log.New(logWriter, "", log.Ltime)}
	path := func(name string) string { return filepath.Join(dir, name) }
	l.files = fileInfo{Dir: dir, Kubeconfig: path("kubeconfig"), SSHConfig: path("ssh_config"), Identity: path("identity"), KnownHosts: path("known_hosts"), Mode: path("mode")}
	ok := false
	defer func() {
		if !ok {
			l.close()
		}
	}()
	l.mode.Store("normal")
	// Separate TLS endpoints use a single short-lived test identity. The
	// tunneled endpoint enforces the original DNS SNI even behind 127.0.0.1.
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		return nil, err
	}
	cert := &x509.Certificate{SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "Macubernetes loopback test"},
		NotBefore: l.start.Add(-time.Minute), NotAfter: l.start.Add(24 * time.Hour),
		DNSNames: []string{apiName}, IPAddresses: []net.IP{net.IPv4(127, 0, 0, 1)},
		BasicConstraintsValid: true, IsCA: true, KeyUsage: x509.KeyUsageCertSign | x509.KeyUsageDigitalSignature,
		ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth}}
	der, err := x509.CreateCertificate(rand.Reader, cert, cert, pub, priv)
	if err != nil {
		return nil, err
	}
	ca := base64.StdEncoding.EncodeToString(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der}))
	listen := func() (net.Listener, error) {
		s, e := net.Listen("tcp4", "127.0.0.1:0")
		if e == nil {
			l.listeners = append(l.listeners, s)
		}
		return s, e
	}
	cfg := map[string]any{"apiVersion": "v1", "kind": "Config", "current-context": "tunnel-lab",
		"users": []any{map[string]any{"name": "lab-user", "user": map[string]any{"token": "synthetic-lab-token"}}}}
	var clusters, contexts []any
	for _, id := range []string{"tunnel", "direct"} {
		ln, e := listen()
		if e != nil {
			return nil, e
		}
		endpoint := ln.Addr().String()
		if id == "tunnel" {
			l.gateway = endpoint
			endpoint = apiName + ":6443"
		}
		c := &tls.Config{MinVersion: tls.VersionTLS12, Certificates: []tls.Certificate{{Certificate: [][]byte{der}, PrivateKey: priv}}}
		srv := &http.Server{ReadHeaderTimeout: 5 * time.Second, IdleTimeout: 30 * time.Second, ErrorLog: log.New(io.Discard, "", 0), Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { l.api(id, w, r) })}
		l.servers = append(l.servers, srv)
		go srv.Serve(tls.NewListener(ln, c))
		clusters = append(clusters, map[string]any{"name": id, "cluster": map[string]any{"server": "https://" + endpoint, "certificate-authority-data": ca}})
		contexts = append(contexts, map[string]any{"name": id + "-lab", "context": map[string]any{"cluster": id, "user": "lab-user", "namespace": "default"}})
	}
	cfg["clusters"] = clusters
	cfg["contexts"] = contexts
	configBytes, err := json.MarshalIndent(cfg, "", "  ")
	if err != nil {
		return nil, err
	}
	ln, err := listen()
	if err != nil {
		return nil, err
	}
	l.files.SSHPort = ln.Addr().(*net.TCPAddr).Port
	hostSigner, _, err := sshKey()
	if err != nil {
		return nil, err
	}
	clientSigner, clientPriv, err := sshKey()
	if err != nil {
		return nil, err
	}
	conf := &ssh.ServerConfig{PublicKeyCallback: func(c ssh.ConnMetadata, key ssh.PublicKey) (*ssh.Permissions, error) {
		if (c.User() == "lab" || c.User() == "lab-node") && string(clientSigner.PublicKey().Marshal()) == string(key.Marshal()) {
			return nil, nil
		}
		return nil, fmt.Errorf("test key required")
	}}
	conf.AddHostKey(hostSigner)
	known := fmt.Sprintf("[127.0.0.1]:%d %s", l.files.SSHPort, ssh.MarshalAuthorizedKey(hostSigner.PublicKey()))
	wrong := path("known_hosts_wrong")
	wrongKey := fmt.Sprintf("[127.0.0.1]:%d %s", l.files.SSHPort, ssh.MarshalAuthorizedKey(clientSigner.PublicKey()))
	alias := func(host, user, knownHosts string) string {
		return fmt.Sprintf("Host %s\n  HostName 127.0.0.1\n  Port %d\n  User %s\n  IdentityFile %q\n  IdentitiesOnly yes\n  IdentityAgent none\n  UserKnownHostsFile %q\n  GlobalKnownHostsFile /dev/null\n  StrictHostKeyChecking yes\n", host, l.files.SSHPort, user, l.files.Identity, knownHosts)
	}
	config := alias("kh-lab", "lab", l.files.KnownHosts) + alias("kh-node-lab", "lab-node", l.files.KnownHosts) +
		alias("kh-node-lab-wrong", "lab-node", wrong)
	for p, b := range map[string][]byte{l.files.Identity: clientPriv, l.files.SSHConfig: []byte(config), l.files.KnownHosts: []byte(known), wrong: []byte(wrongKey), l.files.Mode: []byte("normal\n"), l.files.Kubeconfig: configBytes} {
		if e := os.WriteFile(p, b, 0600); e != nil {
			return nil, e
		}
	}
	go func() {
		for {
			sock, e := ln.Accept()
			if e != nil {
				return
			}
			if l.modeFor("tunnel") == "ssh-down" || ctx.Err() != nil {
				sock.Close()
				continue
			}
			go l.accept(ctx, sock, conf)
		}
	}()
	ok = true
	return l, nil
}

func sshKey() (ssh.Signer, []byte, error) {
	_, key, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		return nil, nil, err
	}
	sig, err := ssh.NewSignerFromKey(key)
	if err != nil {
		return nil, nil, err
	}
	p, err := ssh.MarshalPrivateKey(key, "synthetic Macubernetes lab")
	if err != nil {
		return nil, nil, err
	}
	return sig, pem.EncodeToMemory(p), nil
}

func (l *lab) accept(ctx context.Context, c net.Conn, conf *ssh.ServerConfig) {
	defer c.Close()
	l.mu.Lock()
	l.sessions[c] = struct{}{}
	l.mu.Unlock()
	defer func() { l.mu.Lock(); delete(l.sessions, c); l.mu.Unlock() }()
	if ctx.Err() != nil || l.modeFor("tunnel") == "ssh-down" {
		return
	}
	c.SetDeadline(time.Now().Add(8 * time.Second))
	server, channels, requests, err := ssh.NewServerConn(c, conf)
	if err != nil {
		return
	}
	c.SetDeadline(time.Time{})
	defer server.Close()
	l.log.Print("SSH session ready")
	go ssh.DiscardRequests(requests)
	for ch := range channels {
		if server.User() == "lab-node" {
			if ch.ChannelType() != "session" {
				ch.Reject(ssh.Prohibited, "only the node terminal fixture is available")
				continue
			}
			go labNodeSession(ch)
			continue
		}
		var req struct {
			Host       string
			Port       uint32
			Origin     string
			OriginPort uint32
		}
		if ch.ChannelType() != "direct-tcpip" || ssh.Unmarshal(ch.ExtraData(), &req) != nil || req.Host != apiName || req.Port != 6443 {
			ch.Reject(ssh.Prohibited, "only synthetic Kubernetes API is available")
			continue
		}
		if l.modeFor("tunnel") == "target-down" {
			ch.Reject(ssh.ConnectionFailed, "synthetic target is unavailable")
			continue
		}
		// Never forward to an address supplied by a caller.
		dst, e := net.DialTimeout("tcp4", l.gateway, time.Second)
		if e != nil {
			ch.Reject(ssh.ConnectionFailed, "lab closed")
			continue
		}
		stream, requests, e := ch.Accept()
		if e != nil {
			dst.Close()
			continue
		}
		go ssh.DiscardRequests(requests)
		go func() { io.Copy(dst, stream); dst.Close() }()
		go func() { io.Copy(stream, dst); stream.Close() }()
	}
}

func labNodeSession(channel ssh.NewChannel) {
	stream, requests, err := channel.Accept()
	if err != nil {
		return
	}
	defer stream.Close()
	started := false
	for r := range requests {
		switch r.Type {
		case "pty-req", "window-change":
			r.Reply(true, nil)
		case "shell":
			r.Reply(!started, nil)
			if !started {
				started = true
				go func() {
					defer stream.Close()
					io.WriteString(stream, "Macubernetes Lab node SSH\r\n")
					simulatedShell(stream, stream)
					stream.SendRequest("exit-status", false, ssh.Marshal(struct{ Status uint32 }{0}))
				}()
			}
		default:
			r.Reply(false, nil)
		}
	}
}

func main() {
	root := flag.String("root", os.TempDir(), "parent directory for temporary lab files")
	n := flag.Int("pods", 20, "synthetic pods in each cluster")
	stdin := flag.Bool("stdio", false, "set mode from stdin lines, exit on EOF")
	flag.Parse()
	ctx, cancel := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer cancel()
	l, err := setup(*root, *n, os.Stderr)
	if err != nil {
		log.Fatal(err)
	}
	defer l.close()
	if *stdin {
		go func() {
			defer cancel()
			scanner := bufio.NewScanner(os.Stdin)
			for scanner.Scan() {
				mode := strings.TrimSpace(scanner.Text())
				if mode == "exit" {
					return
				}
				l.switchMode(mode)
			}
		}()
	} else {
		go l.control(ctx)
	}
	json.NewEncoder(os.Stdout).Encode(l.files)
	<-ctx.Done()
}
