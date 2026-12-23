package main

import (
	"bufio"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"sync/atomic"
	"testing"
	"time"
	"unicode/utf8"

	"github.com/vibecodingworks/macubernetes/engine/pb"
	"google.golang.org/grpc"
	"google.golang.org/grpc/credentials/insecure"
	"google.golang.org/grpc/test/bufconn"
)

func testRequest(t *testing.T, command string, value any) *pb.Request {
	t.Helper()
	data, err := json.Marshal(value)
	if err != nil {
		t.Fatal(err)
	}
	return &pb.Request{Command: command, Token: "test", Payload: string(data)}
}

func nextStream(t *testing.T, stream pb.Engine_SubscribeClient, state string) streamEvent {
	t.Helper()
	msg, err := stream.Recv()
	if err != nil {
		t.Fatal(state, err)
	}
	var event streamEvent
	if err = json.Unmarshal([]byte(msg.Payload), &event); err != nil || event.State != state || event.StreamID == "" {
		t.Fatalf("expected %s, got %+v %v", state, event, err)
	}
	var fields map[string]any
	json.Unmarshal([]byte(msg.Payload), &fields)
	for _, key := range []string{"state", "streamID", "stage", "error", "text", "localPort"} {
		if _, ok := fields[key]; !ok {
			t.Fatalf("missing required field %s", key)
		}
	}
	if state == "error" || state == "closed" {
		if _, err := stream.Recv(); err != io.EOF {
			t.Fatal("missing end-of-stream", err)
		}
	}
	return event
}

func untilText(t *testing.T, stream pb.Engine_SubscribeClient, marker string) {
	t.Helper()
	var buf strings.Builder
	for buf.Len() < 4096 {
		buf.WriteString(nextStream(t, stream, "output").Text)
		if strings.Contains(buf.String(), marker) {
			return
		}
	}
	t.Fatalf("missing %q", marker)
}

func localStream(t *testing.T, port int) net.Conn {
	t.Helper()
	c, err := net.DialTimeout("tcp4", fmt.Sprintf("127.0.0.1:%d", port), 2*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	c.SetDeadline(time.Now().Add(3 * time.Second))
	return c
}

func checkPing(t *testing.T, port int) {
	t.Helper()
	c := localStream(t, port)
	defer c.Close()
	if _, err := io.WriteString(c, "ping"); err != nil {
		t.Fatal(err)
	}
	var b [4]byte
	if _, err := io.ReadFull(c, b[:]); err != nil || string(b[:]) != "pong" {
		t.Fatalf("ping got %q / %v", b, err)
	}
}

// Offline integration through the generated gRPC service and a disposable
// fixture. Its synthetic shell implements a handful of literal responses and
// its forward endpoint answers in memory. No user cluster or program is used.
func TestPodStreams(t *testing.T) {
	bin := os.Getenv("KH_STREAM_LAB_BIN")
	if bin == "" {
		t.Skip("set KH_STREAM_LAB_BIN to the local lab built with -tags streamtest")
	}
	ctx, cancel := context.WithTimeout(t.Context(), 40*time.Second)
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
	logs, err := cmd.StderrPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err = cmd.Start(); err != nil {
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
	if err = json.NewDecoder(stdout).Decode(&files); err != nil {
		t.Fatal(err)
	}
	modes := make(chan string, 16)
	go func() {
		scanner := bufio.NewScanner(logs)
		for scanner.Scan() {
			if _, mode, ok := strings.Cut(scanner.Text(), "tunnel mode "); ok {
				modes <- mode
			}
		}
	}()
	mode := func(t *testing.T, name string) {
		t.Helper()
		fmt.Fprintln(stdin, name)
		select {
		case got := <-modes:
			if name != got {
				t.Fatal(name, got)
			}
		case <-time.After(3 * time.Second):
			t.Fatal("no fixture acknowledgment", name)
		}
	}
	listener := bufconn.Listen(1 << 20)
	g := grpc.NewServer()
	srv := &server{token: "test", active: make(map[string]subscription)}
	pb.RegisterEngineServer(g, srv)
	go g.Serve(listener)
	defer g.Stop()
	client, err := grpc.NewClient("passthrough:///fixture", grpc.WithTransportCredentials(insecure.NewCredentials()),
		grpc.WithContextDialer(func(ctx context.Context, _ string) (net.Conn, error) { return listener.DialContext(ctx) }))
	if err != nil {
		t.Fatal(err)
	}
	defer client.Close()
	rpc := pb.NewEngineClient(client)
	for _, profile := range []Profile{
		{ID: "a", File: files.Kubeconfig, Context: "direct-lab", Namespace: "default"},
		{ID: "b", File: files.Kubeconfig, Context: "tunnel-lab", Namespace: "default", SSH: true, Host: "kh-lab", SSHConfig: files.SSHConfig},
	} {
		t.Run(profile.Context, func(t *testing.T) {
			testCtx, stop := context.WithTimeout(ctx, 25*time.Second)
			defer stop()
			subscribe := func(ctx context.Context, command string, q any) pb.Engine_SubscribeClient {
				t.Helper()
				sub, err := rpc.Subscribe(ctx, testRequest(t, command, q))
				if err != nil {
					t.Fatal(err)
				}
				return sub
			}
			call := func(command string, q streamControl, state string) {
				t.Helper()
				resp, err := rpc.Call(testCtx, testRequest(t, command, q))
				if err != nil {
					t.Fatal(err)
				}
				var event streamEvent
				if json.Unmarshal([]byte(resp.Payload), &event) != nil || event.State != state || event.StreamID != q.StreamID {
					t.Fatal(command, event)
				}
			}
			open := func(ctx context.Context) Pod {
				pods := subscribe(ctx, "subscribe", profile)
				for {
					msg, err := pods.Recv()
					if err != nil {
						t.Fatal(err)
					}
					var e Event
					json.Unmarshal([]byte(msg.Payload), &e)
					if e.State == "blocked" || e.State == "retrying" {
						t.Fatal(e.Stage, e.Message)
					}
					if e.State == "online" {
						for _, p := range e.Pods {
							if strings.HasPrefix(p.Name, "api-gateway-") {
								return p
							}
						}
						t.Fatal("missing lab Pod")
					}
				}
			}
			pod := open(testCtx)
			q := streamRequest{Profile: profile, Namespace: pod.Namespace, UID: pod.UID, Name: pod.Name, Container: "proxy", Shell: "/bin/sh", RemotePort: 8080}
			openStream := func(ctx context.Context, command, id string) pb.Engine_SubscribeClient {
				t.Helper()
				req := q
				req.StreamID = id
				return subscribe(ctx, command, req)
			}
			if profile.SSH {
				for _, denial := range []struct {
					mode, stage string
					readDenied  bool
				}{
					{"document-unauthorized", "auth", false},
					{"document-forbidden", "rbac", true},
					{"streams-forbidden", "rbac", false},
				} {
					mode(t, denial.mode)
					for _, op := range []string{"terminal", "forward"} {
						e := nextStream(t, openStream(testCtx, op, denial.mode+"-"+op), "error")
						if e.Stage != denial.stage || e.ReadDenied != denial.readDenied || e.LocalPort != 0 || e.Text != "" {
							t.Fatal(denial.mode, op, e)
						}
						if denial.mode == "streams-forbidden" && !strings.Contains(e.Error, "create pods/") {
							t.Fatal(e)
						}
					}
				}
				mode(t, "replaced-before-stream")
				if e := nextStream(t, openStream(testCtx, "terminal", "stale"), "error"); e.Stage != "stale" {
					t.Fatal(e)
				}
				for _, cmd := range []string{"terminal", "forward"} {
					mode(t, "replaced-during-stream")
					if e := nextStream(t, openStream(testCtx, cmd, "post-upgrade-"+cmd), "error"); e.Stage != "stale" {
						t.Fatal(e)
					}
					mode(t, "normal")
				}
			}
			q.Shell = ""
			auto := openStream(testCtx, "terminal", "auto-shell")
			if e := nextStream(t, auto, "ready"); e.Shell != "/bin/ash" {
				t.Fatal("proxy did not fall back from Bash and sh to ash", e)
			}
			untilText(t, auto, "Macubernetes Lab")
			call("terminalInput", streamControl{StreamID: "auto-shell", Text: "exit\r"}, "ok")
			untilText(t, auto, "logout")
			nextStream(t, auto, "closed")
			q.Shell = "/bin/sh"
			terminal := openStream(testCtx, "terminal", "term")
			nextStream(t, terminal, "ready")
			untilText(t, terminal, "Macubernetes Lab")
			if e := nextStream(t, openStream(testCtx, "terminal", "term"), "error"); e.Stage != "session" {
				t.Fatal(e)
			}
			call("terminalResize", streamControl{StreamID: "term", Columns: 120, Rows: 48}, "ok")
			call("terminalInput", streamControl{StreamID: "term", Text: "hello\r"}, "ok")
			untilText(t, terminal, "Hello from Macubernetes Lab")
			forward := openStream(testCtx, "forward", "pf")
			port := nextStream(t, forward, "ready").LocalPort
			if port <= 0 {
				t.Fatal("invalid local port", port)
			}
			checkPing(t, port)
			checkPing(t, port)
			q.LocalPort = port
			if e := nextStream(t, openStream(testCtx, "forward", "occupied"), "error"); e.Stage != "forward" {
				t.Fatal(e)
			}
			q.LocalPort = 0
			call("terminalInput", streamControl{StreamID: "pf", Text: "hello"}, "error")
			call("terminalInput", streamControl{StreamID: "term", Text: "exit\r"}, "ok")
			untilText(t, terminal, "logout")
			nextStream(t, terminal, "closed")
			call("terminalInput", streamControl{StreamID: "term", Text: "hello"}, "error")
			checkPing(t, port)
			hanging := localStream(t, port)
			defer hanging.Close()
			io.WriteString(hanging, "p")
			call("streamClose", streamControl{StreamID: "pf"}, "ok")
			nextStream(t, forward, "closed")
			var b [1]byte
			if _, err := hanging.Read(b[:]); err == nil || os.IsTimeout(err) {
				t.Fatal("accepted connection leaked", err)
			}
			assertPortClosed(t, port)
			t.Log("shell ready, resize, stdin, logout; isolated forward with occupied-port collision, ping/pong, explicit shutdown")
			cancelCtx, closeRPC := context.WithCancel(testCtx)
			forward = openStream(cancelCtx, "forward", "canceled")
			port = nextStream(t, forward, "ready").LocalPort
			closeRPC()
			assertPortClosed(t, port)
			if !profile.SSH && !testing.Short() {
				before := snapshotStreams(t, srv)
				for i := range 100 {
					op := "terminal"
					if i%2 == 1 {
						op = "forward"
					}
					id := fmt.Sprintf("cycle-%d", i)
					stream := openStream(testCtx, op, id)
					port := nextStream(t, stream, "ready").LocalPort
					if port > 0 {
						checkPing(t, port)
					} else {
						untilText(t, stream, "$ ")
					}
					call("streamClose", streamControl{StreamID: id}, "ok")
					nextStream(t, stream, "closed")
					if port > 0 {
						assertPortClosed(t, port)
					}
				}
				after := snapshotStreams(t, srv)
				t.Logf("100 cycles (50 TTY, 50 TCP): before %+v, after %+v", before, after)
				if after.Streams != 0 || after.Heap > before.Heap+(4<<20) || after.Goroutines > before.Goroutines+8 || after.FDs > before.FDs+2 {
					t.Fatal("retained resources after stream churn")
				}
			}
			terminal = openStream(testCtx, "terminal", "session-2")
			nextStream(t, terminal, "ready")
			untilText(t, terminal, "$ ")
			forward = openStream(testCtx, "forward", "session-3")
			port = nextStream(t, forward, "ready").LocalPort
			if profile.SSH {
				mode(t, "ssh-down")
			} else {
				open(testCtx) // same profile, new generation
			}
			nextStream(t, terminal, "error")
			nextStream(t, forward, "error")
			assertPortClosed(t, port)
			call("terminalInput", streamControl{StreamID: "session-2", Text: "hello"}, "error")
			t.Log("subscription cancel and generation/SSH loss released listeners and invalidated input")
		})
	}
}

func TestShellStartupAndFallback(t *testing.T) {
	stream, empty := shellStartup(strings.NewReader("startup\r\n" + shellReadyMarker + "\r\n$ "))
	if empty || stream == nil {
		t.Fatal("terminal startup marker not recognized")
	}
	output, err := io.ReadAll(stream)
	if err != nil || string(output) != "startup\r\n$ " {
		t.Fatalf("unexpected startup output %q, %v", output, err)
	}
	for _, sample := range []struct {
		input string
		empty bool
	}{{"", true}, {"output before an exit", false}, {strings.Repeat("x", terminalChunk+1), false}} {
		stream, empty := shellStartup(strings.NewReader(sample.input))
		if stream != nil || empty != sample.empty {
			t.Fatal("unexpected startup state", empty)
		}
	}
	notFound := `exec: "/bin/bash": stat /bin/bash: no such file or directory`
	for _, sample := range []struct {
		reason, message, candidate string
		fallback                   bool
	}{
		{"InternalError", notFound, "/bin/bash", true},
		{"InternalError", notFound, "/bin/sh", false},
		{"InternalError", `exec: "/bin/bash": permission denied`, "/bin/bash", false},
		{"NonZeroExitCode", "command terminated with exit code 127", "/bin/bash", false},
		{"Forbidden", notFound, "/bin/bash", false},
	} {
		exit := shellExit{Status: "Failure", Reason: sample.reason, Message: sample.message}
		if exit.missing(sample.candidate) != sample.fallback {
			t.Fatal("incorrect fallback", sample)
		}
	}
}

func TestAutoBashWithNoninteractiveStartup(t *testing.T) {
	const bash = "/bin/bash"
	if _, err := os.Stat(bash); os.IsNotExist(err) {
		t.Skip("local Bash unavailable")
	}
	home := t.TempDir()
	startup := filepath.Join(home, "bash-env")
	if err := os.WriteFile(startup, []byte("exit 0\n"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(home, ".bashrc"), []byte("printf '%s\\n' 'interactive startup ran'\n"), 0600); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	args := podShellArgs(bash, true)
	cmd := exec.CommandContext(ctx, args[0], args[1:]...)
	cmd.Env = []string{"HOME=" + home, "BASH_ENV=" + startup, "PATH=/usr/bin:/bin", "TERM=dumb"}
	cmd.Stdin = strings.NewReader("exit\n")
	out, err := cmd.CombinedOutput()
	if err != nil || !strings.Contains(string(out), shellReadyMarker) || !strings.Contains(string(out), "interactive startup ran") {
		t.Fatalf("Bash did not reach the probe and normal interactive startup: %v, %q", err, out)
	}
}

func assertPortClosed(t *testing.T, port int) {
	t.Helper()
	end := time.Now().Add(2 * time.Second)
	for {
		c, err := net.DialTimeout("tcp4", fmt.Sprintf("127.0.0.1:%d", port), 200*time.Millisecond)
		if err != nil {
			return
		}
		c.Close()
		if time.Now().After(end) {
			t.Fatal("listener leaked", port)
		}
		time.Sleep(10 * time.Millisecond)
	}
}

func TestStreamValidation(t *testing.T) {
	var requests atomic.Int32
	s, profile, _ := resourceFixture(t, func(w http.ResponseWriter, r *http.Request) {
		requests.Add(1)
		http.Error(w, "private", http.StatusForbidden)
	})
	base := streamRequest{Profile: profile, StreamID: "invalid", Name: "pod", Namespace: "development", UID: "uid", Container: "api", Shell: "/bin/bash", RemotePort: 8080}
	for _, change := range []func(*streamRequest){
		func(q *streamRequest) { q.UID = "" },
		func(q *streamRequest) { q.Name = "../pods" },
		func(q *streamRequest) { q.Namespace = "another" },
		func(q *streamRequest) { q.Shell = "echo hi" },
		func(q *streamRequest) { q.Container = "name/other" },
		func(q *streamRequest) { q.Rows = 100000 },
		func(q *streamRequest) { q.LocalPort = -1; q.Shell = "" },
		func(q *streamRequest) { q.RemotePort = 65536; q.Shell = "" },
	} {
		q := base
		change(&q)
		bad := s.runPodStream(t.Context(), q, q.Shell != "", func(streamEvent) bool { return false })
		if bad == nil || bad.stage != "config" {
			t.Fatalf("invalid request %v", bad)
		}
	}
	if requests.Load() != 0 {
		t.Fatal("validation contacted API")
	}
}

func TestStreamUTF8AndBoundedOutput(t *testing.T) {
	p := &podStream{ctx: t.Context()}
	source := strings.Repeat("a", terminalChunk-1) + "文" + strings.Repeat("汉字", 10240)
	var got strings.Builder
	if ok := p.terminalOutput(strings.NewReader(source), func(e streamEvent) bool {
		if len(e.Text) > terminalChunk || !utf8.ValidString(e.Text) {
			t.Fatal("invalid output frame")
		}
		got.WriteString(e.Text)
		return true
	}); !ok || got.String() != source {
		t.Fatal("split output lost data")
	}
}

type streamResources struct {
	Heap                     uint64
	Goroutines, FDs, Streams int
}

func snapshotStreams(t *testing.T, s *server) streamResources {
	t.Helper()
	time.Sleep(100 * time.Millisecond)
	runtime.GC()
	runtime.GC()
	var m runtime.MemStats
	runtime.ReadMemStats(&m)
	fds, err := os.ReadDir("/dev/fd")
	if err != nil {
		t.Fatal(err)
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	return streamResources{m.HeapAlloc, runtime.NumGoroutine(), len(fds), len(s.streams)}
}

func TestStreamInputAndReplacement(t *testing.T) {
	profile := Profile{ID: "demo"}
	live := &activeClient{profile: profile, lifetime: t.Context()}
	s := &server{active: map[string]subscription{"demo": {live: live}}}
	ctx, cancel := context.WithCancelCause(t.Context())
	defer cancel(nil)
	p := &podStream{ctx: ctx, cancel: cancel, terminal: true, live: live, query: readQuery{UID: "original", Name: "pod", Namespace: "dev"}, input: make(chan string, 1)}
	if bad := s.register("one", p); bad != nil {
		t.Fatal(bad)
	}
	send := func(text string) string {
		return s.control("terminalInput", streamControl{StreamID: "one", Text: text}).State
	}
	if send("before ready") != "error" {
		t.Fatal("accepted premature input")
	}
	p.ready.Store(true)
	if send(strings.Repeat("a", maxTerminalInput+1)) != "error" || send("one") != "ok" || send("two") != "error" || <-p.input != "one" {
		t.Fatal("terminal queue bounds or order")
	}
	s.podChanged(live, Pod{UID: "new", Name: "pod", Namespace: "dev"}, false)
	if send("after replacement") != "error" || context.Cause(ctx).(*problem).stage != "stale" {
		t.Fatal("old stream survived replacement")
	}
}

func TestStreamRejectRedirect(t *testing.T) {
	var count atomic.Int32
	s, p, _ := resourceFixture(t, func(w http.ResponseWriter, r *http.Request) {
		if count.Add(1) == 1 {
			http.Redirect(w, r, "/redirect", http.StatusTemporaryRedirect)
			return
		}
		http.Error(w, "must not be contacted", http.StatusForbidden)
	})
	pipe := podStream{ctx: t.Context(), live: s.currentClient(p)}
	_, bad := pipe.upgrade(pipe.live.client.base+"/exec", "exec", "v4.channel.k8s.io")
	if bad == nil || bad.stage != "api" || count.Load() != 1 {
		t.Fatal("redirect replay", bad, count.Load())
	}
}
