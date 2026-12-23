package main

import (
	"context"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"
	"golang.org/x/crypto/ssh/agent"
)

type labAgent struct {
	agent.Agent
	signatures atomic.Int32
}

func (a *labAgent) Sign(k ssh.PublicKey, b []byte) (*ssh.Signature, error) {
	sig, err := a.Agent.Sign(k, b)
	if err == nil {
		a.signatures.Add(1)
	}
	return sig, err
}

// Exercise OpenSSH's ProxyJump child and agent signing without the user's ssh
// configuration or agent. Only the fixture key is loaded in this memory agent.
func TestEngineJumpAgent(t *testing.T) {
	bin := os.Getenv("KH_ENGINE")
	if bin == "" {
		t.Skip("set KH_ENGINE to enable a two-hop test")
	}
	l, err := setup(t.TempDir(), 20, io.Discard)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(l.close)
	dir, err := os.MkdirTemp("/tmp", "kh-agent-")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(dir) })
	raw, err := os.ReadFile(l.files.Identity)
	if err != nil {
		t.Fatal(err)
	}
	key, err := ssh.ParseRawPrivateKey(raw)
	if err != nil {
		t.Fatal(err)
	}
	signer, err := ssh.NewSignerFromKey(key)
	if err != nil {
		t.Fatal(err)
	}
	keyring := &labAgent{Agent: agent.NewKeyring()}
	if err := keyring.Add(agent.AddedKey{PrivateKey: key}); err != nil {
		t.Fatal(err)
	}
	agentPath := filepath.Join(dir, "agent.sock")
	sock, err := net.Listen("unix", agentPath)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { sock.Close() })
	go func() {
		for {
			c, err := sock.Accept()
			if err != nil {
				return
			}
			go func() { defer c.Close(); agent.ServeAgent(keyring, c) }()
		}
	}()

	// Both SSH daemons forward a single synthetic address. The first maps it
	// exclusively to the second SSH port; the second maps it to the TLS API.
	first, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(t.Context())
	jump := &lab{
		gateway:  fmt.Sprintf("127.0.0.1:%d", l.files.SSHPort),
		sessions: make(map[net.Conn]struct{}),
		log:      l.log,
	}
	jump.mode.Store("normal")
	t.Cleanup(func() { cancel(); first.Close(); jump.killSSH() })
	jumpKey, _, err := sshKey()
	if err != nil {
		t.Fatal(err)
	}
	server := &ssh.ServerConfig{PublicKeyCallback: func(md ssh.ConnMetadata, k ssh.PublicKey) (*ssh.Permissions, error) {
		if md.User() == "lab" && string(k.Marshal()) == string(signer.PublicKey().Marshal()) {
			return nil, nil
		}
		return nil, fmt.Errorf("fixture identity only")
	}}
	server.AddHostKey(jumpKey)
	go func() {
		for {
			c, err := first.Accept()
			if err != nil {
				return
			}
			go jump.accept(ctx, c, server)
		}
	}()
	port := first.Addr().(*net.TCPAddr).Port
	write := func(name string, data []byte) string {
		t.Helper()
		path := filepath.Join(dir, name)
		if err := os.WriteFile(path, data, 0600); err != nil {
			t.Fatal(err)
		}
		return path
	}
	pubFile := write("public.pub", ssh.MarshalAuthorizedKey(signer.PublicKey()))
	hosts, err := os.ReadFile(l.files.KnownHosts)
	if err != nil {
		t.Fatal(err)
	}
	_, target, ok := strings.Cut(string(hosts), " ")
	if !ok {
		t.Fatal("missing target host key")
	}
	hostFile := write("hosts", []byte(fmt.Sprintf("[127.0.0.1]:%d %skh-target %s", port, ssh.MarshalAuthorizedKey(jumpKey.PublicKey()), target)))
	config := write("ssh_config", []byte(fmt.Sprintf(`Host kh-jump
 HostName 127.0.0.1
 Port %d
Host kh-through-jump
 HostName %s
 Port 6443
 HostKeyAlias kh-target
 ProxyJump kh-jump
Host *
 User lab
 BatchMode yes
 IdentityAgent %s
 IdentityFile %s
 IdentitiesOnly yes
 UserKnownHostsFile %s
 GlobalKnownHostsFile none
 StrictHostKeyChecking yes
`, port, apiName, agentPath, pubFile, hostFile)))
	c := startEngine(t, bin, l)
	p := l.tunnelProfile("jump")
	p["sshConfig"], p["sshKnownHosts"], p["host"] = config, hostFile, "kh-through-jump"
	feed := c.subscribe(t, ctx, p)
	verifySnapshot(t, feed.wait(t, "online", 10*time.Second), "10.32.")
	if n := keyring.signatures.Load(); n < 2 {
		t.Fatalf("expected both hops to authenticate with the test agent, got %d signatures", n)
	}
	l.waitSessions(t, 1)
	jump.waitSessions(t, 1)
	cancel()
	l.waitSessions(t, 0)
	jump.waitSessions(t, 0)
}
