package main

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/vibecodingworks/macubernetes/engine/pb"
	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/credentials/insecure"
	"google.golang.org/grpc/status"
)

type engineClient struct {
	pb.EngineClient
	token string
	home  string
	kill  func() error
}

type pod struct {
	UID, Name, Namespace, Node, IP, Ready string
	Restarts                              int
	Images, Containers                    []string
}

type event struct {
	State, Stage, Message string
	Pods                  []pod
	err                   error
}

func (c engineClient) call(t *testing.T, command string, profile obj, timeout time.Duration) string {
	t.Helper()
	b, err := json.Marshal(profile)
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(t.Context(), timeout)
	defer cancel()
	r, err := c.Call(ctx, &pb.Request{Token: c.token, Command: command, Payload: string(b)}, grpc.WaitForReady(true))
	if err != nil {
		t.Fatal(command, err)
	}
	if r.Error != "" {
		t.Fatal(command, r.Error)
	}
	return r.Payload
}

type events <-chan event

func (c engineClient) subscribe(t *testing.T, ctx context.Context, p obj) events {
	t.Helper()
	b, err := json.Marshal(p)
	if err != nil {
		t.Fatal(err)
	}
	s, err := c.Subscribe(ctx, &pb.Request{Token: c.token, Command: "subscribe", Payload: string(b)})
	if err != nil {
		t.Fatal(err)
	}
	out := make(chan event, 32)
	go func() {
		defer close(out)
		for {
			var e event
			r, err := s.Recv()
			if err == nil {
				err = json.Unmarshal([]byte(r.Payload), &e)
			}
			e.err = err
			select {
			case <-ctx.Done():
				return
			case out <- e:
			}
			if err != nil {
				return
			}
		}
	}()
	return out
}

func (s events) wait(t *testing.T, state string, timeout time.Duration) event {
	t.Helper()
	timer := time.NewTimer(timeout)
	defer timer.Stop()
	start := time.Now()
	for {
		select {
		case <-timer.C:
			t.Fatalf("timeout waiting %s", state)
		case e, ok := <-s:
			if !ok || e.err != nil {
				t.Fatalf("stream ended waiting %s (%v)", state, e.err)
			}
			t.Logf("%s %s after %s (pods=%d)", e.State, e.Stage, time.Since(start).Round(time.Millisecond), len(e.Pods))
			if e.State == state && (state != "online" || e.Pods != nil) {
				return e
			}
			if e.State == "blocked" {
				t.Fatalf("unexpected block: %s", e.Message)
			}
		}
	}
}

func startEngine(t *testing.T, path string, l *lab) engineClient {
	t.Helper()
	return startEngineWithLog(t, path, l, os.Stderr)
}

func startEngineWithLog(t *testing.T, path string, l *lab, log io.Writer) engineClient {
	t.Helper()
	dir, err := os.MkdirTemp("/tmp", "kh-grpc-")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(dir) })
	socket := filepath.Join(dir, "engine.sock")
	cmd := exec.Command(path, "--socket", socket)
	cmd.Env = []string{"PATH=/usr/bin:/bin", "HOME=" + dir, "TMPDIR=" + dir, "KUBECONFIG=" + l.files.Kubeconfig, "NO_PROXY=*"}
	stdin, err := cmd.StdinPipe()
	if err != nil {
		t.Fatal(err)
	}
	cmd.Stderr = log
	if err = cmd.Start(); err != nil {
		t.Fatal(err)
	}
	crashed := false
	t.Cleanup(func() {
		stdin.Close()
		quit := make(chan error, 1)
		go func() { quit <- cmd.Wait() }()
		select {
		case err := <-quit:
			if crashed {
				return
			}
			if err != nil {
				t.Error(err)
			}
		case <-time.After(4 * time.Second):
			cmd.Process.Kill()
			<-quit
			t.Error("engine did not stop on stdin EOF")
		}
		if _, err := os.Stat(socket); !os.IsNotExist(err) {
			t.Errorf("stale socket after EOF: %v", err)
		}
	})
	key := make([]byte, 32)
	if _, err := rand.Read(key); err != nil {
		t.Fatal(err)
	}
	token := hex.EncodeToString(key)
	if _, err := fmt.Fprintln(stdin, token); err != nil {
		t.Fatal(err)
	}
	conn, err := grpc.NewClient("unix://"+socket, grpc.WithTransportCredentials(insecure.NewCredentials()), grpc.WithDefaultCallOptions(grpc.MaxCallRecvMsgSize(32<<20)))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { conn.Close() })
	c := engineClient{EngineClient: pb.NewEngineClient(conn), token: token, home: dir, kill: func() error {
		err := cmd.Process.Kill()
		crashed = err == nil
		return err
	}}
	if c.call(t, "ping", nil, 5*time.Second) != "pong" {
		t.Fatal("ping failed")
	}
	ctx, cancel := context.WithTimeout(t.Context(), time.Second)
	defer cancel()
	if _, err := c.Call(ctx, &pb.Request{Token: "bad session", Command: "ping"}); status.Code(err) != codes.Unauthenticated {
		t.Fatalf("unauthenticated ping: %v", err)
	}
	info, err := os.Stat(socket)
	if err != nil || info.Mode().Perm() != 0600 {
		t.Fatalf("unsafe socket permissions: %v", err)
	}
	return c
}

func (l *lab) setMode(t *testing.T, mode string) {
	t.Helper()
	l.switchMode(mode)
	if l.modeFor("tunnel") != mode {
		t.Fatal("invalid lab mode", mode)
	}
	t.Logf("tunnel mode %s", mode)
}

func (l *lab) waitSessions(t *testing.T, n int) {
	t.Helper()
	deadline := time.Now().Add(4 * time.Second)
	for {
		l.mu.Lock()
		count := len(l.sessions)
		l.mu.Unlock()
		if count == n {
			return
		}
		if time.Now().After(deadline) {
			t.Fatalf("have %d ssh connections, expected %d", count, n)
		}
		time.Sleep(20 * time.Millisecond)
	}
}

func verifySnapshot(t *testing.T, e event, prefix string) int {
	t.Helper()
	if len(e.Pods) != 20 {
		t.Fatalf("expected 20 pods, got %d", len(e.Pods))
	}
	restart := -1
	for _, p := range e.Pods {
		if !strings.HasPrefix(p.IP, prefix) || len(p.Images) == 0 || p.Ready == "" || p.Namespace == "" {
			t.Fatalf("wrong cluster or missing pod fields: %+v", p)
		}
		if strings.HasPrefix(p.Name, "api-gateway-") {
			restart = p.Restarts
		}
	}
	if restart < 0 {
		t.Fatal("missing watch subject")
	}
	return restart
}

func (l *lab) tunnelProfile(id string) obj {
	return obj{
		"id": id, "file": l.files.Kubeconfig, "context": "tunnel-lab", "demo": true,
		"ssh": true, "host": "kh-lab", "sshConfig": l.files.SSHConfig, "sshKnownHosts": l.files.KnownHosts,
	}
}

func TestEngine(t *testing.T) {
	path := os.Getenv("KH_ENGINE")
	if path == "" {
		t.Skip("set KH_ENGINE to the compiled engine binary to exercise real OpenSSH and gRPC")
	}
	l, err := setup(t.TempDir(), 20, io.Discard)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(l.close)
	c := startEngine(t, path, l)
	tunnel := l.tunnelProfile("a")
	direct := obj{"id": "b", "file": l.files.Kubeconfig, "context": "direct-lab"}
	var contexts []obj
	if err := json.Unmarshal([]byte(c.call(t, "inspect", tunnel, 2*time.Second)), &contexts); err != nil || len(contexts) != 2 {
		t.Fatal("inspect", err, len(contexts))
	}
	probe := func(p obj, expected string) {
		t.Helper()
		var e event
		if err := json.Unmarshal([]byte(c.call(t, "test", p, 12*time.Second)), &e); err != nil || e.State != expected {
			t.Fatalf("probe expected %s: %+v (%v)", expected, e, err)
		}
		t.Log("probe", e.State, e.Stage)
	}
	probe(tunnel, "online")
	l.waitSessions(t, 0)
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	a := c.subscribe(t, ctx, tunnel)
	b := c.subscribe(t, ctx, direct)
	initialA := a.wait(t, "online", 10*time.Second)
	initialB := b.wait(t, "online", 5*time.Second)
	firstA := verifySnapshot(t, initialA, "10.32.")
	firstB := verifySnapshot(t, initialB, "10.54.")
	l.waitSessions(t, 1)
	if verifySnapshot(t, a.wait(t, "online", 8*time.Second), "10.32.") == firstA {
		t.Fatal("WATCH did not modify the gateway pod")
	}
	if verifySnapshot(t, b.wait(t, "online", 8*time.Second), "10.54.") == firstB {
		t.Fatal("direct WATCH did not modify the gateway pod")
	}
	streamsCtx, closeStreams := context.WithTimeout(ctx, 30*time.Second)
	defer closeStreams()
	sshDemo := c.openDemo(t, streamsCtx, tunnel, initialA.Pods)
	directDemo := c.openDemo(t, streamsCtx, direct, initialB.Pods)
	l.setMode(t, "blackhole")
	outage := time.Now()
	directDemo.exercise(t)
	failure := a.wait(t, "retrying", 15*time.Second)
	if failure.Pods != nil || failure.Stage != "api" {
		t.Fatal("blackhole should identify an API fault and retain cached rows")
	}
	sshDemo.disconnected(t)
	directDemo.exercise(t)
	closeStreams()
	t.Log("API timeout released SSH terminal and port. Direct terminal and HTTP forward remained responsive.")
	// The other context keeps streaming while the SSH-backed API is stuck.
	verifySnapshot(t, b.wait(t, "online", 8*time.Second), "10.54.")
	probe(direct, "online")
	if os.Getenv("KH_LONG") == "1" {
		for time.Since(outage) < 60*time.Second {
			verifySnapshot(t, b.wait(t, "online", 8*time.Second), "10.54.")
		}
	}
	ping := time.Now()
	if c.call(t, "ping", nil, time.Second) != "pong" {
		t.Fatal("ping during outage failed")
	}
	t.Logf("outage %s, concurrent ping %s", time.Since(outage).Round(time.Millisecond), time.Since(ping).Round(time.Microsecond))
	l.setMode(t, "normal")
	verifySnapshot(t, a.wait(t, "online", 40*time.Second), "10.32.")
	l.waitSessions(t, 1)
	l.setMode(t, "ssh-down")
	if e := a.wait(t, "retrying", 14*time.Second); e.Pods != nil || e.Stage != "ssh" {
		t.Fatal("SSH loss should identify an SSH fault and retain cached rows")
	}
	l.waitSessions(t, 0)
	l.setMode(t, "normal")
	verifySnapshot(t, a.wait(t, "online", 8*time.Second), "10.32.")
	l.waitSessions(t, 1)
	// A new subscription with the same profile ID should tear down the old one.
	tunnel["namespace"] = "platform"
	replacement := c.subscribe(t, ctx, tunnel)
	rows := replacement.wait(t, "online", 10*time.Second).Pods
	if len(rows) != 8 {
		t.Fatalf("expected 8 platform pods, got %d", len(rows))
	}
	for _, row := range rows {
		if row.Namespace != "platform" {
			t.Fatal("namespace mismatch")
		}
	}
	l.waitSessions(t, 1)
	cancel()
	l.waitSessions(t, 0)
	for _, mode := range []string{"forbidden", "unauthorized"} {
		l.setMode(t, mode)
		probe(tunnel, "blocked")
		l.waitSessions(t, 0)
	}
	l.setMode(t, "target-down")
	probe(tunnel, "retrying")
	l.waitSessions(t, 0)
	l.setMode(t, "normal")
	tunnel["tlsName"] = "wrong.macubernetes.invalid"
	probe(tunnel, "blocked")
	l.waitSessions(t, 0)
}

// A dead engine can no longer run its own deferred tunnel cleanup. The SSH
// guard must notice EOF on its private pipe and terminate its forwarded socket.
func TestEngineCrash(t *testing.T) {
	path := os.Getenv("KH_ENGINE")
	if path == "" {
		t.Skip("set KH_ENGINE to test forced engine death")
	}
	l, err := setup(t.TempDir(), 20, io.Discard)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(l.close)
	c := startEngine(t, path, l)
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	p := l.tunnelProfile("crash")
	a := c.subscribe(t, ctx, p)
	verifySnapshot(t, a.wait(t, "online", 8*time.Second), "10.32.")
	l.waitSessions(t, 1)
	start := time.Now()
	if err := c.kill(); err != nil {
		t.Fatal(err)
	}
	l.waitSessions(t, 0)
	t.Logf("SSH disconnected %s after engine SIGKILL", time.Since(start).Round(time.Millisecond))
	c2 := startEngine(t, path, l)
	verifySnapshot(t, c2.subscribe(t, ctx, p).wait(t, "online", 8*time.Second), "10.32.")
	cancel()
	l.waitSessions(t, 0)
}

func TestEngineScale(t *testing.T) {
	path := os.Getenv("KH_ENGINE")
	if path == "" || os.Getenv("KH_SCALE") != "1" {
		t.Skip("set KH_SCALE=1 and KH_ENGINE to test large lists")
	}
	for _, n := range []int{1000, 10000} {
		t.Run(fmt.Sprint(n), func(t *testing.T) {
			l, err := setup(t.TempDir(), n, io.Discard)
			if err != nil {
				t.Fatal(err)
			}
			t.Cleanup(l.close)
			c := startEngine(t, path, l)
			p := l.tunnelProfile("large")
			ctx, cancel := context.WithCancel(t.Context())
			defer cancel()
			start := time.Now()
			a := c.subscribe(t, ctx, p)
			e := a.wait(t, "online", 15*time.Second)
			if len(e.Pods) != n {
				t.Fatalf("expected %d rows, got %d", n, len(e.Pods))
			}
			t.Logf("%d pods, from Subscribe to decoded gRPC snapshot %s", n, time.Since(start).Round(time.Millisecond))
			if len(a.wait(t, "online", 10*time.Second).Pods) != n {
				t.Fatal("snapshot changed size")
			}
			cancel()
			l.waitSessions(t, 0)
		})
	}
}
