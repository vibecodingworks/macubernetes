package main

import (
	"context"
	"encoding/json"
	"net/http"
	"net/url"
	"regexp"
	"slices"
	"sync"
	"sync/atomic"
	"time"

	"github.com/vibecodingworks/macubernetes/engine/pb"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
	"k8s.io/apimachinery/pkg/util/validation"
	"k8s.io/streaming/pkg/httpstream"
)

type streamRequest struct {
	Profile    Profile `json:"profile"`
	StreamID   string  `json:"streamID"`
	Namespace  string  `json:"namespace"`
	Name       string  `json:"name"`
	UID        string  `json:"uid"`
	Container  string  `json:"container"`
	Shell      string  `json:"shell"`
	Columns    int     `json:"columns"`
	Rows       int     `json:"rows"`
	LocalPort  int     `json:"localPort"`
	RemotePort int     `json:"remotePort"`
}

type streamEvent struct {
	ReadDenied bool   `json:"readDenied,omitempty"`
	StreamID   string `json:"streamID"`
	State      string `json:"state"`
	Stage      string `json:"stage"`
	Error      string `json:"error"`
	Text       string `json:"text"`
	Shell      string `json:"shell,omitempty"`
	LocalPort  int    `json:"localPort"`
}

type streamControl struct {
	StreamID string `json:"streamID"`
	Text     string `json:"text"`
	Columns  int    `json:"columns"`
	Rows     int    `json:"rows"`
}

type terminalSize struct{ Width, Height uint16 }

type podStream struct {
	ctx       context.Context
	cancel    context.CancelCauseFunc
	live      *activeClient
	query     readQuery
	terminal  bool
	nodeShell bool
	ready     atomic.Bool
	input     chan string
	resize    chan terminalSize
}

const (
	maxTerminalInput = 16 << 10
	maxPodStreams    = 16
)

var streamIDPattern = regexp.MustCompile(`^[a-zA-Z0-9_.-]{1,128}$`)

func streamFailure(id string, bad *problem) streamEvent {
	return streamEvent{StreamID: id, State: "error", Stage: bad.stage, Error: bad.message, ReadDenied: bad.readDenied}
}

func validSize(columns, rows int) bool {
	return columns > 0 && columns <= 4096 && rows > 0 && rows <= 4096
}

func (s *server) streamControl(ctx context.Context, req *pb.Request) (*pb.Response, error) {
	var q streamControl
	if len(req.Payload) > maxTerminalInput*6+1024 || json.Unmarshal([]byte(req.Payload), &q) != nil || !streamIDPattern.MatchString(q.StreamID) {
		return nil, status.Error(codes.InvalidArgument, "Invalid stream request")
	}
	if ctx.Err() != nil {
		return nil, ctx.Err()
	}
	return payload(s.control(req.Command, q), nil)
}

func (s *server) control(command string, q streamControl) streamEvent {
	ok := streamEvent{State: "ok", StreamID: q.StreamID}
	fail := func(stage, message string) streamEvent { return streamFailure(q.StreamID, blocked(stage, message)) }
	s.mu.Lock()
	defer s.mu.Unlock()
	p := s.streams[q.StreamID]
	if command == "streamClose" {
		if p != nil {
			p.cancel(nil)
		}
		return ok
	}
	if p == nil || !p.terminal || !p.ready.Load() || p.ctx.Err() != nil || p.live.lifetime.Err() != nil || s.active[p.live.profile.ID].live != p.live {
		return fail("session", "终端未就绪或已关闭。")
	}
	switch command {
	case "terminalInput":
		if len(q.Text) == 0 || len(q.Text) > maxTerminalInput {
			return fail("config", "单次输入须为 1 到 16,384 字节。")
		}
		select {
		case p.input <- q.Text:
		default:
			return fail("terminal", "终端繁忙，本次输入未发送。")
		}
	case "terminalResize":
		if !validSize(q.Columns, q.Rows) {
			return fail("config", "终端尺寸无效。")
		}
		// Only the most recent pending resize is relevant. Input is FIFO.
		select {
		case <-p.resize:
		default:
		}
		p.resize <- terminalSize{uint16(q.Columns), uint16(q.Rows)}
	default:
		return fail("config", "终端操作无效。")
	}
	return ok
}

// Consume deletion/replacement immediately from the existing Pod watch. The
// session pointer distinguishes generations even if profile and UID match.
func (s *server) podChanged(live *activeClient, pod Pod, deleted bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	for _, p := range s.streams {
		if p.live != live || p.query.UID == "" {
			continue
		}
		same := pod.UID == p.query.UID
		if (same && (deleted || pod.Phase == "Terminating" || pod.Phase == "Succeeded" || pod.Phase == "Failed")) ||
			(!same && !deleted && p.query.Namespace == pod.Namespace && p.query.Name == pod.Name) {
			p.cancel(blocked("stale", "Pod 已被替换或终止，会话已关闭。"))
		}
	}
}

func (s *server) register(id string, p *podStream) *problem {
	s.mu.Lock()
	defer s.mu.Unlock()
	if p.live.lifetime.Err() != nil || s.active[p.live.profile.ID].live != p.live {
		return streamOffline()
	}
	if s.streams == nil {
		s.streams = make(map[string]*podStream)
	}
	if s.streams[id] != nil {
		return blocked("session", "会话标识重复，请重新打开。")
	}
	if len(s.streams) >= maxPodStreams {
		// A canceled stream still owns its ID and a bounded RPC slot until
		// Send returns, but it no longer competes with healthy API sessions.
		active := 0
		for _, other := range s.streams {
			if other.ctx.Err() == nil && other.live.lifetime.Err() == nil && s.active[other.live.profile.ID].live == other.live {
				active++
			}
		}
		if active >= maxPodStreams {
			return blocked("session", "请先关闭部分日志、终端或端口转发。")
		}
	}
	s.streams[id] = p
	if p.nodeShell {
		if p.live.nodeShells == nil {
			p.live.nodeShells = new(sync.WaitGroup)
		}
		p.live.nodeShells.Add(1)
	}
	return nil
}

func (s *server) unregisterStream(id string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	delete(s.streams, id)
}

func (p *podStream) prepareTerminal(columns, rows int) {
	p.input = make(chan string, 16)
	p.resize = make(chan terminalSize, 1)
	p.resize <- terminalSize{uint16(columns), uint16(rows)}
}

// Cancel only the upstream request if delivery stalls. The gRPC handler
// remains the sole sender and must not return before Send itself completes.
func boundedPodSend[T any](p *podStream, send func(T) bool) func(T) bool {
	expire := func() { p.cancel(blocked("session", "输出超时，会话已关闭。请重新打开。")) }
	return func(event T) bool {
		if p.ctx.Err() != nil || p.live.lifetime.Err() != nil {
			return false
		}
		timer := time.AfterFunc(streamDeliveryTimeout, expire)
		ok := send(event)
		if !timer.Stop() {
			expire() // Ensure the cause is visible even if the callback has only just started.
			return false
		}
		return ok
	}
}

func streamOffline() *problem {
	return blocked("session", "集群连接已断开或切换，请重新打开会话。")
}

func (s *server) subscribePod(req *pb.Request, stream pb.Engine_SubscribeServer) error {
	var q streamRequest
	if json.Unmarshal([]byte(req.Payload), &q) != nil || !streamIDPattern.MatchString(q.StreamID) {
		return status.Error(codes.InvalidArgument, "Invalid stream request")
	}
	var sendErr error
	send := func(e streamEvent) bool {
		if sendErr != nil || stream.Context().Err() != nil {
			return false
		}
		e.StreamID = q.StreamID
		var msg *pb.Response
		msg, sendErr = payload(e, nil)
		if sendErr == nil {
			sendErr = stream.Send(msg)
		}
		return sendErr == nil
	}
	var bad *problem
	if req.Command == "nodeShell" {
		bad = s.runNodeShell(stream.Context(), q, send)
	} else {
		bad = s.runPodStream(stream.Context(), q, req.Command == "terminal", send)
	}
	if bad != nil {
		send(streamFailure(q.StreamID, bad))
	} else {
		send(streamEvent{State: "closed"})
	}
	return sendErr
}

func (s *server) runPodStream(parent context.Context, q streamRequest, terminal bool, send func(streamEvent) bool) *problem {
	live := s.currentClient(q.Profile)
	if live == nil {
		return streamOffline()
	}
	query := readQuery{Profile: q.Profile, Resource: "pods", Namespace: q.Namespace, Name: q.Name, UID: q.UID}
	path, namespace, bad := query.target(live.client, true)
	if bad != nil {
		return bad
	}
	query.Namespace = namespace
	if terminal {
		if q.Columns == 0 && q.Rows == 0 {
			q.Columns, q.Rows = 80, 24
		}
		if (q.Shell != "" && !slices.Contains(podShells, q.Shell)) || !validSize(q.Columns, q.Rows) || len(validation.IsDNS1123Label(q.Container)) != 0 {
			return blocked("config", "请选择有效的容器、Shell 和终端尺寸。")
		}
	} else if q.RemotePort < 1 || q.RemotePort > 65535 || q.LocalPort < 0 || q.LocalPort > 65535 {
		return blocked("config", "远程端口须为 1 到 65535，本地端口可用 0 自动分配。")
	}
	ctx, cancel := context.WithCancelCause(parent)
	defer cancel(nil)
	p := &podStream{ctx: ctx, cancel: cancel, live: live, query: query, terminal: terminal}
	if terminal {
		p.prepareTerminal(q.Columns, q.Rows)
	}
	if bad = s.register(q.StreamID, p); bad != nil {
		return bad
	}
	defer s.unregisterStream(q.StreamID)
	stop := context.AfterFunc(live.lifetime, func() { cancel(streamOffline()) })
	defer stop()
	timer := time.AfterFunc(12*time.Second, func() { cancel(blocked("api", "建立会话超时，请检查网络和代理的 SPDY 支持。")) })
	defer timer.Stop()
	bad = p.run(q, path, timer, boundedPodSend(p, send))
	if cause, ok := context.Cause(ctx).(*problem); ok {
		return cause
	}
	if ctx.Err() != nil {
		return nil
	}
	if s.currentClient(q.Profile) != live {
		return streamOffline()
	}
	return bad
}

func (p *podStream) checkPod(path, container string) *problem {
	if p.live.lifetime.Err() != nil || p.ctx.Err() != nil {
		return streamOffline()
	}
	data, bad := p.query.fetchObject(p.ctx, p.live.client, path)
	if bad != nil {
		return bad
	}
	var pod podJSON
	if json.Unmarshal(data, &pod) != nil || pod.Metadata.DeletionTimestamp != nil || pod.Status.Phase != "Running" {
		return blocked("stale", "Pod 未运行或正在终止。")
	}
	if p.terminal && !slices.Contains(pod.row().ShellContainers, container) {
		return blocked("stale", "所选容器未运行，请选择正在运行的容器。")
	}
	return nil
}

func (p *podStream) run(q streamRequest, path string, timer *time.Timer, send func(streamEvent) bool) *problem {
	ready := func(port int, shell string) bool {
		if !timer.Stop() || p.ctx.Err() != nil || p.live.lifetime.Err() != nil {
			return false
		}
		p.ready.Store(true)
		return send(streamEvent{State: "ready", LocalPort: port, Shell: shell})
	}
	if p.terminal {
		return p.runShell(q, path, func(shell string) bool { return ready(0, shell) }, send)
	}
	conn, bad := p.checkedUpgrade(path, q.Container, path+"/portforward", "portforward", "portforward.k8s.io")
	if bad != nil {
		return bad
	}
	defer conn.Close()
	return p.forward(conn, q.LocalPort, q.RemotePort, func(port int) bool { return ready(port, "") })
}

func (p *podStream) checkedUpgrade(path, container, endpoint, subresource, protocol string) (httpstream.Connection, *problem) {
	// Kubernetes exposes no UID precondition on these name-based subresources.
	// Verify both sides of the upgrade before opening channels or a listener.
	if bad := p.checkPod(path, container); bad != nil {
		return nil, bad
	}
	conn, bad := p.upgrade(endpoint, subresource, protocol)
	if bad != nil {
		return nil, bad
	}
	if bad = p.checkPod(path, container); bad != nil {
		conn.Close()
		return nil, bad
	}
	return conn, nil
}

var podShells = []string{"/bin/bash", "/bin/sh", "/bin/ash", "/bin/dash", "/usr/bin/bash", "/usr/bin/sh", "/busybox/sh"}

const shellReadyMarker = "MACUBERNETES_SHELL_READY"

func podShellArgs(candidate string, auto bool) []string {
	args := []string{candidate}
	if !auto {
		return args
	}
	if candidate == "/bin/bash" || candidate == "/usr/bin/bash" {
		// Bash loads BASH_ENV before a noninteractive -c, even when the real
		// interactive shell would not load it. Keep the probe independent of
		// those scripts. The exec below starts the interactive shell normally.
		args = append(args, "-p")
	}
	// Confirm that the fixed executable started before accepting input.
	return append(args, "-c", `printf '%s\n' `+shellReadyMarker+`; exec "$0" -i`, candidate)
}

func (p *podStream) runShell(q streamRequest, path string, ready func(string) bool, send func(streamEvent) bool) *problem {
	auto := q.Shell == ""
	candidates := []string{q.Shell}
	if auto {
		candidates = podShells
	}
	for _, candidate := range candidates {
		values := url.Values{"command": podShellArgs(candidate, auto), "container": {q.Container}, "stdin": {"true"}, "stdout": {"true"}, "tty": {"true"}}
		conn, bad := p.checkedUpgrade(path, q.Container, path+"/exec?"+values.Encode(), "exec", "v4.channel.k8s.io")
		if bad != nil {
			return bad
		}
		missing, bad := p.shell(conn, candidate, auto, func() bool { return ready(candidate) }, send)
		conn.Close()
		if !missing {
			return bad
		}
	}
	return blocked("terminal", "此容器没有可用的 Bash、sh、ash 或 dash。可在其他容器中打开终端。")
}

// Select the HTTP/1.1 transport before the TLS handshake. Normal LIST/WATCH
// and GET requests keep their HTTP/2 pool even when several streams are open.
type apiTransport struct{ normal, upgrade http.RoundTripper }

func (a apiTransport) RoundTrip(req *http.Request) (*http.Response, error) {
	if req.Header.Get("Upgrade") != "" {
		return a.upgrade.RoundTrip(req)
	}
	return a.normal.RoundTrip(req)
}
