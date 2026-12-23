package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"net"
	"net/url"
	"os"
	"os/exec"
	"strconv"
	"strings"
	"testing"
	"time"
)

func events(t *testing.T, p Profile) (<-chan Event, func()) {
	t.Helper()
	ctx, cancel := context.WithCancel(context.Background())
	out := make(chan Event, 64)
	done := make(chan struct{})
	go func() {
		defer close(done)
		defer close(out)
		RunSession(ctx, p, func(e Event) {
			select {
			case out <- e:
			case <-ctx.Done():
			}
		})
	}()
	stop := func() {
		cancel()
		select {
		case <-done:
		case <-time.After(2 * time.Second):
			t.Error("cancel did not release subscriptions promptly")
		}
	}
	t.Cleanup(stop)
	return out, stop
}
func expect(t *testing.T, feed <-chan Event, state string, timeout time.Duration) Event {
	t.Helper()
	deadline := time.After(timeout)
	for {
		select {
		case <-deadline:
			t.Fatalf("timed out waiting for %s", state)
		case event, ok := <-feed:
			if !ok {
				t.Fatalf("session ended before %s", state)
			}
			t.Logf("%s %s %s (%d pods)", event.State, event.Stage, event.Message, len(event.Pods))
			if state == event.State {
				return event
			}
			if event.State == "blocked" {
				t.Fatalf("unexpected stop: %s", event.Message)
			}
		}
	}
}

// KH_LAB_BIN points at a locally built ../lab. The fixture will only forward
// to its own TLS endpoint, and is never given access to user SSH config.
func TestTunnelRecovery(t *testing.T) {
	bin := os.Getenv("KH_LAB_BIN")
	if bin == "" {
		t.Skip("set KH_LAB_BIN to enable local SSH/TLS fault injection")
	}
	cmd := exec.Command(bin, "-stdio")
	input, _ := cmd.StdinPipe()
	output, _ := cmd.StdoutPipe()
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { input.Close(); cmd.Wait() })
	var lab struct {
		Kubeconfig string
		SSHConfig  string `json:"ssh_config"`
		Identity   string
		KnownHosts string `json:"known_hosts"`
		SSHPort    int    `json:"ssh_port"`
	}
	if err := json.NewDecoder(output).Decode(&lab); err != nil {
		t.Fatal(err)
	}
	original, _ := os.ReadFile(lab.Kubeconfig)
	tunnel := Profile{File: lab.Kubeconfig, Context: "tunnel-lab", SSH: true, Host: "kh-lab", SSHConfig: lab.SSHConfig}
	direct := Profile{File: lab.Kubeconfig, Context: "direct-lab"}
	contexts, err := Inspect(tunnel)
	if err != nil || len(contexts) != 2 || contexts[0].Name != tunnel.Context {
		t.Fatalf("contexts: %#v %v", contexts, err)
	}
	a, stopA := events(t, tunnel)
	b, stopB := events(t, direct)
	if len(expect(t, a, "online", 5*time.Second).Pods) != 20 {
		t.Fatal("incomplete SSH list")
	}
	if len(expect(t, b, "online", 5*time.Second).Pods) != 20 {
		t.Fatal("incomplete direct list")
	}
	mode := func(m string) {
		if _, err := fmt.Fprintln(input, m); err != nil {
			t.Fatal(err)
		}
		time.Sleep(130 * time.Millisecond)
	}
	mode("blackhole")
	failure := expect(t, a, "retrying", 10*time.Second)
	if failure.Stage != "api" || failure.Pods != nil {
		t.Fatal("failed to retain snapshot during API blackhole")
	}
	expect(t, b, "online", 6*time.Second)
	mode("normal")
	expect(t, a, "online", 6*time.Second)
	mode("ssh-down")
	expect(t, a, "retrying", 3*time.Second)
	mode("normal")
	expect(t, a, "online", 7*time.Second)
	mode("forbidden")
	revoked := expect(t, a, "blocked", 12*time.Second)
	if revoked.Stage != "rbac" || revoked.Pods == nil || len(revoked.Pods) != 0 {
		t.Fatal("blocked session did not clear revoked resources")
	}
	stopA()
	stopB()

	mode("gone")
	tunnel.Host = "127.0.0.1"
	tunnel.SSHConfig = "/dev/null"
	tunnel.SSHKnownHosts = lab.KnownHosts
	tunnel.Port = strconv.Itoa(lab.SSHPort)
	tunnel.Key = lab.Identity
	tunnel.User = "lab"
	tunnel.Namespace = "default"
	c, stopC := events(t, tunnel)
	if len(expect(t, c, "online", 5*time.Second).Pods) != 8 {
		t.Fatal("failed namespace or 410 relist")
	}
	stopC()

	mode("normal")
	verifyBlocked := func(p Profile, stage string) {
		t.Helper()
		feed, stop := events(t, p)
		observed := expect(t, feed, "blocked", 4*time.Second)
		stop()
		if observed.Stage != stage {
			t.Fatalf("wanted %s, got %s", stage, observed.Stage)
		}
	}
	invalid := tunnel
	invalid.SSHKnownHosts = "/dev/null"
	verifyBlocked(invalid, "ssh")
	invalid = tunnel
	invalid.TLSName = "invalid.example"
	verifyBlocked(invalid, "tls")
	mode("unauthorized")
	verifyBlocked(tunnel, "auth")
	mode("normal")

	// Run the tunnel owner in a separate copy of this test executable. It exits
	// without calling close, replicating an abrupt engine exit and pipe EOF.
	worker := exec.Command(os.Args[0], "-test.run=^TestExitWithoutCleanup$")
	worker.Env = append(os.Environ(), "KH_TEST_ALIAS_FILE="+lab.SSHConfig)
	outputAddr, err := worker.Output()
	if err == nil || worker.ProcessState.ExitCode() != 42 {
		t.Fatalf("missing abrupt exit: %v %s", err, outputAddr)
	}
	addr := strings.TrimSpace(string(outputAddr))
	if !strings.HasPrefix(addr, "127.0.0.1:") {
		t.Fatal("unexpected forward address")
	}
	timeout := time.Now().Add(2 * time.Second)
	for {
		conn, err := net.DialTimeout("tcp4", addr, 200*time.Millisecond)
		if err != nil {
			break
		}
		conn.Close()
		if time.Now().After(timeout) {
			t.Fatal("orphaned SSH forward survived engine exit")
		}
		time.Sleep(100 * time.Millisecond)
	}

	now, _ := os.ReadFile(tunnel.File)
	if !bytes.Equal(original, now) {
		t.Fatal("kubeconfig modified")
	}
}

func TestExitWithoutCleanup(t *testing.T) {
	alias := os.Getenv("KH_TEST_ALIAS_FILE")
	if alias == "" {
		t.Skip("invoked by TestTunnelRecovery")
	}
	api, _ := url.Parse("https://api.macubernetes.invalid:6443")
	f, bad := openTunnel(context.Background(), Profile{SSH: true, SSHConfig: alias, Host: "kh-lab"}, api)
	if bad != nil {
		t.Fatal(bad)
	}
	fmt.Println(f.address)
	os.Exit(42)
}
