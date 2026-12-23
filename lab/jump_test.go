package main

import (
	"bytes"
	"context"
	"encoding/json"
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
	// Prove both hops can sign only through the private, in-memory
	// agent. The sole private identity file belongs to this disposable lab.
	clear(raw)
	if err := os.Remove(l.files.Identity); err != nil {
		t.Fatal("fixture identity removal failed")
	}
	verifyConfig := checkJumpConfig(t, l.files.Kubeconfig)
	t.Cleanup(verifyConfig)
	p := l.tunnelProfile("jump")
	p["sshConfig"], p["sshKnownHosts"], p["host"] = config, hostFile, "kh-through-jump"
	direct := obj{"id": "jump-direct", "file": l.files.Kubeconfig, "context": "direct-lab"}
	prior := keyring.signatures.Load()
	c := startEngine(t, bin, l)
	live, closeStreams := context.WithTimeout(ctx, 42*time.Second)
	defer closeStreams()
	straight := c.subscribe(t, ctx, direct)
	firstDirect := straight.wait(t, "online", 9*time.Second)
	directRestarts := verifySnapshot(t, firstDirect, "10.54.")
	directDemo := c.openDemo(t, live, direct, firstDirect.Pods)
	checkLogs(t, c, direct, "direct", firstDirect.Pods)
	l.waitSessions(t, 0)
	jump.waitSessions(t, 0)
	if keyring.signatures.Load() != prior {
		t.Fatal("direct profile triggered agent signatures")
	}
	verifyConfig()
	feed := c.subscribe(t, ctx, p)
	firstEvent := feed.wait(t, "online", 10*time.Second)
	restarts := verifySnapshot(t, firstEvent, "10.32.")
	if n := keyring.signatures.Load() - prior; n < 2 {
		t.Fatal("both hops must authenticate with the private agent")
	} else {
		t.Logf("agent signed %d times through kh-through-jump and kh-jump with no identity file", n)
	}
	l.waitSessions(t, 1)
	jump.waitSessions(t, 1)
	tty := c.openDemo(t, live, p, firstEvent.Pods)
	checkLogs(t, c, p, "tunnel", firstEvent.Pods)
	checkWatch := func(stream events, network string, previous int) int {
		t.Helper()
		current := verifySnapshot(t, stream.wait(t, "online", 9*time.Second), network)
		if current == previous {
			t.Fatal("watch did not modify test Pod")
		}
		return current
	}
	checkWatch(feed, "10.32.", restarts)
	directRestarts = checkWatch(straight, "10.54.", directRestarts)
	tty.exercise(t)
	directDemo.exercise(t)
	t.Log("direct+ProxyJump LIST=20 WATCH=MODIFIED logs=current+previous/two-containers Exec=SPDY-v4/pwd PortForward=SPDY/HTTP-200")
	verifyConfig()
	prior = keyring.signatures.Load()
	l.setMode(t, "ssh-down")
	feed.wait(t, "retrying", 12*time.Second)
	tty.disconnected(t)
	directDemo.exercise(t)
	checkLogs(t, c, direct, "direct", firstDirect.Pods)
	verifyConfig()
	l.setMode(t, "normal")
	recovered := feed.wait(t, "online", 15*time.Second)
	current := verifySnapshot(t, recovered, "10.32.")
	if n := keyring.signatures.Load() - prior; n < 2 {
		t.Fatal("reconnect bypassed private agent")
	}
	l.waitSessions(t, 1)
	jump.waitSessions(t, 1)
	again := c.openDemo(t, live, p, recovered.Pods)
	checkLogs(t, c, p, "tunnel", recovered.Pods)
	checkWatch(feed, "10.32.", current)
	checkWatch(straight, "10.54.", directRestarts)
	again.exercise(t)
	directDemo.exercise(t)
	t.Log("SSH loss closed the old TTY and listener; direct remained responsive; fresh ProxyJump LIST+WATCH+logs+Exec+forward passed")
	verifyConfig()
	closeStreams()
	cancel()
	l.waitSessions(t, 0)
	jump.waitSessions(t, 0)
	t.Log("both SSH hop session counts returned to zero")
}

// Reading the fixture's JSON confirms current-context as well as all original
// bytes, inode identity, last-modified timestamp and permissions after teardown.
func checkJumpConfig(t *testing.T, name string) func() {
	t.Helper()
	src, err := os.ReadFile(name)
	if err != nil {
		t.Fatal("missing isolated kubeconfig")
	}
	info, err := os.Stat(name)
	if err != nil {
		t.Fatal("cannot stat isolated kubeconfig")
	}
	return func() {
		t.Helper()
		now, err := os.ReadFile(name)
		latest, statErr := os.Stat(name)
		var config struct {
			Current string `json:"current-context"`
		}
		if err != nil || statErr != nil || !os.SameFile(info, latest) || !latest.ModTime().Equal(info.ModTime()) ||
			info.Mode() != latest.Mode() || !bytes.Equal(src, now) || json.Unmarshal(now, &config) != nil || config.Current != "tunnel-lab" {
			t.Fatal("isolated kubeconfig changed")
		}
		t.Log("kubeconfig bytes, inode, mtime, mode and current-context=tunnel-lab unchanged")
	}
}
