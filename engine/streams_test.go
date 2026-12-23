package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"strings"
	"testing"
	"time"

	"k8s.io/apimachinery/pkg/util/httpstream"
	streamspdy "k8s.io/apimachinery/pkg/util/httpstream/spdy"
	"k8s.io/client-go/rest"
	"k8s.io/client-go/tools/portforward"
	"k8s.io/client-go/tools/remotecommand"
	"k8s.io/client-go/transport/spdy"
)

// Only run against the lab binary built with -tags streamtest. The test never
// loads a default kubeconfig and the lab has no command execution or proxy code.
func TestLabStreams(t *testing.T) {
	bin := os.Getenv("KH_STREAM_LAB_BIN")
	if bin == "" {
		t.Skip("set KH_STREAM_LAB_BIN to a local lab built with -tags streamtest")
	}
	ctx, cancel := context.WithTimeout(t.Context(), 25*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, bin, "-stdio", "-root", t.TempDir())
	stdin, err := cmd.StdinPipe()
	if err != nil {
		t.Fatal(err)
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	defer func() {
		stdin.Close()
		if err := cmd.Wait(); err != nil {
			t.Error(err)
		}
	}()
	var files struct {
		Kubeconfig string
		SSHConfig  string `json:"ssh_config"`
	}
	if err := json.NewDecoder(stdout).Decode(&files); err != nil {
		t.Fatal(err)
	}
	profiles := []Profile{
		{File: files.Kubeconfig, Context: "direct-lab"},
		{File: files.Kubeconfig, Context: "tunnel-lab", SSH: true, Host: "kh-lab", SSHConfig: files.SSHConfig},
	}
	for _, p := range profiles {
		t.Run(p.Context, func(t *testing.T) { streamProbe(t, ctx, p) })
	}
}

func streamProbe(t *testing.T, parent context.Context, p Profile) {
	ctx, cancel := context.WithTimeout(parent, 10*time.Second)
	defer cancel()
	dst, bad := resolve(ctx, p)
	if bad != nil {
		t.Fatal(bad)
	}
	var tun *tunnel
	if p.SSH {
		if dst.url.Host != "api.macubernetes.invalid:6443" {
			t.Fatal("unexpected lab API host")
		}
		tun, bad = openTunnel(ctx, p, dst.url)
		if bad != nil {
			t.Fatal(bad)
		}
		defer tun.close()
	} else if dst.url.Hostname() != "127.0.0.1" {
		t.Fatal("expected a loopback lab")
	}
	client, closeIdle, bad := dst.client(tun)
	if bad != nil {
		t.Fatal(bad)
	}
	defer closeIdle()
	k := kube{http: client, base: dst.base(), endpoint: dst.base() + "/api/v1/namespaces/default/pods"}
	pods, _, bad := k.list(ctx)
	if bad != nil || len(pods) == 0 {
		t.Fatal("no lab pods", bad)
	}
	path := k.endpoint + "/" + pods.rows()[0].Name
	logs, bad := k.get(ctx, path+"/log?follow=true")
	if bad != nil {
		t.Fatal(bad)
	}
	scanner := bufio.NewScanner(logs)
	lines := 0
	for scanner.Scan() {
		lines++
		if strings.Contains(scanner.Text(), "GET /healthz") {
			break
		}
	}
	logs.Close()
	if lines != 11 || scanner.Err() != nil {
		t.Fatalf("follow log lines=%d (%v)", lines, scanner.Err())
	}
	t.Log("Logs follow received history and first live line")

	// The default client-go SPDY round tripper does not inherit rest.Config.Dial.
	// Supply the engine dialer via the upgrade transport; preserve the API URL,
	// TLS verification, Host and original authentication wrappers for both paths.
	upgrade := func() (http.RoundTripper, spdy.Upgrader) {
		tlsCfg, err := rest.TLSConfigFor(dst.cfg)
		if err != nil {
			t.Fatal(err)
		}
		tr := &http.Transport{TLSClientConfig: tlsCfg, DialContext: (&net.Dialer{Timeout: 3 * time.Second}).DialContext}
		if tun != nil {
			tr.DialContext = tun.dial
		}
		up, err := streamspdy.NewRoundTripperWithConfig(streamspdy.RoundTripperConfig{UpgradeTransport: tr})
		if err != nil {
			t.Fatal(err)
		}
		wrapped, err := rest.HTTPWrappersForConfig(dst.cfg, up)
		if err != nil {
			t.Fatal(err)
		}
		return wrapped, up
	}
	endpoint := func(suffix string) *url.URL {
		u, err := url.Parse(path + suffix)
		if err != nil {
			t.Fatal(err)
		}
		return u
	}
	rt, up := upgrade()
	runner, err := remotecommand.NewSPDYExecutorRejectRedirects(rt, up, http.MethodPost, endpoint("/exec?command=kh-smoke&stdout=true"))
	if err != nil {
		t.Fatal(err)
	}
	var out bytes.Buffer
	if err := runner.StreamWithContext(ctx, remotecommand.StreamOptions{Stdout: &out}); err != nil {
		t.Fatal("exec upgrade", err)
	}
	if out.String() != "fixture stdout\n" {
		t.Fatalf("unexpected response: %q", out.String())
	}
	t.Log("Exec SPDY v4.channel.k8s.io received fixture stdout and Success status")

	rt, up = upgrade()
	dialer := spdy.NewDialer(up, &http.Client{Transport: rt, Timeout: 4 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}, http.MethodPost, endpoint("/portforward"))
	verifyPortForward(t, ctx, dialer)
	t.Log("Port Forward SPDY portforward.k8s.io loopback ping/pong")

	ws := rest.CopyConfig(dst.cfg)
	ws.Proxy = func(*http.Request) (*url.URL, error) { return nil, nil }
	if tun != nil {
		if ws.ServerName == "" {
			ws.ServerName = dst.url.Hostname()
		}
		ws.Wrap(func(rt http.RoundTripper) http.RoundTripper { return websocketForward{rt, tun.address} })
	}
	runner, err = remotecommand.NewWebSocketExecutor(ws, http.MethodGet, endpoint("/exec?command=kh-smoke&stdout=true").String())
	if err != nil {
		t.Fatal(err)
	}
	out.Reset()
	if err := runner.StreamWithContext(ctx, remotecommand.StreamOptions{Stdout: &out}); err != nil {
		t.Fatal("websocket exec upgrade", err)
	}
	if out.String() != "fixture stdout\n" {
		t.Fatalf("unexpected response: %q", out.String())
	}
	t.Log("Exec WebSocket v5.channel.k8s.io received fixture stdout and Success status")
	wsDialer, err := portforward.NewSPDYOverWebsocketDialer(endpoint("/portforward"), ws)
	if err != nil {
		t.Fatal(err)
	}
	verifyPortForward(t, ctx, wsDialer)
	t.Log("Port Forward WebSocket SPDY/3.1+portforward.k8s.io loopback ping/pong")
}

// The client-go websocket dialer also ignores Config.Dial. Route only the
// transport to the pre-established loopback forward. The TLS name set above and
// the HTTP Host on the wire must still match the original API origin.
type websocketForward struct {
	next    http.RoundTripper
	address string
}

func (w websocketForward) RoundTrip(r *http.Request) (*http.Response, error) {
	clone := r.Clone(r.Context())
	clone.Header.Set("Host", r.URL.Host)
	clone.URL.Host = w.address
	return w.next.RoundTrip(clone)
}

func verifyPortForward(t *testing.T, ctx context.Context, dialer httpstream.Dialer) {
	t.Helper()
	stop := make(chan struct{})
	ready := make(chan struct{})
	pf, err := portforward.NewOnAddresses(dialer, []string{"127.0.0.1"}, []string{"0:8080"}, stop, ready, io.Discard, io.Discard)
	if err != nil {
		t.Fatal(err)
	}
	done := make(chan error, 1)
	go func() { done <- pf.ForwardPorts() }()
	select {
	case <-ctx.Done():
		close(stop)
		t.Fatal(ctx.Err())
	case err := <-done:
		t.Fatal("port-forward upgrade", err)
	case <-ready:
	}
	defer func() {
		close(stop)
		select {
		case err := <-done:
			if err != nil {
				t.Error(err)
			}
		case <-time.After(time.Second):
			t.Error("port-forward did not stop")
		}
	}()
	ports, err := pf.GetPorts()
	if err != nil || len(ports) != 1 || ports[0].Remote != 8080 {
		t.Fatal("no forwarded port", err)
	}
	sock, err := net.DialTimeout("tcp4", fmt.Sprintf("127.0.0.1:%d", ports[0].Local), time.Second)
	if err != nil {
		t.Fatal(err)
	}
	defer sock.Close()
	sock.SetDeadline(time.Now().Add(2 * time.Second))
	if _, err := io.WriteString(sock, "ping"); err != nil {
		t.Fatal(err)
	}
	buf := make([]byte, 4)
	if _, err := io.ReadFull(sock, buf); err != nil || string(buf) != "pong" {
		t.Fatalf("wrong port-forward response %q: %v", buf, err)
	}
}
