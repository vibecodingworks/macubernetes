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
	"net/http/httptrace"
	"strconv"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	"k8s.io/streaming/pkg/httpstream"
	"k8s.io/streaming/pkg/httpstream/spdy"
)

// net/http retains any bytes it read beyond the 101 headers in Body. Consume
// these first, keeping net.Conn deadlines, addresses and TLS writes intact.
type upgradedConn struct {
	net.Conn
	body   io.ReadCloser
	closed sync.Once
}

func (c *upgradedConn) Read(b []byte) (int, error) { return c.body.Read(b) }

// Cancellation and the SPDY close path can race. Close the body once and
// acknowledge subsequent closes so SPDY need not keep an error waiter alive.
func (c *upgradedConn) Close() error {
	var err error
	c.closed.Do(func() { err = c.body.Close() })
	return err
}

func (p *podStream) upgrade(endpoint, resource, protocol string) (httpstream.Connection, *problem) {
	var raw net.Conn
	trace := &httptrace.ClientTrace{GotConn: func(c httptrace.GotConnInfo) { raw = c.Conn }}
	req, err := http.NewRequestWithContext(httptrace.WithClientTrace(p.ctx, trace), http.MethodPost, endpoint, nil)
	if err != nil {
		return nil, blocked("config", "Pod API 地址无效。")
	}
	req.Header.Set("Connection", "Upgrade")
	req.Header.Set("Upgrade", "SPDY/3.1")
	req.Header.Set(httpstream.HeaderProtocolVersion, protocol)
	// Exactly one POST: no redirects, fallback, credential restart or replay.
	if p.live.lifetime.Err() != nil {
		return nil, streamOffline()
	}
	resp, err := p.live.client.http.Transport.RoundTrip(req)
	if err != nil {
		return nil, networkIssue(err)
	}
	if resp.StatusCode != http.StatusSwitchingProtocols {
		resp.Body.Close()
		switch resp.StatusCode {
		case http.StatusForbidden:
			return nil, blocked("rbac", fmt.Sprintf("当前身份无权创建此会话（403，create pods/%s）。", resource))
		case http.StatusNotFound, http.StatusGone:
			return nil, blocked("stale", "Pod 或会话接口不存在，请重新选择。")
		case http.StatusBadRequest, http.StatusUpgradeRequired, http.StatusOK:
			return nil, blocked("api", "无法建立 SPDY 会话，请检查容器和 API 代理。")
		default:
			return nil, statusIssue(resp.StatusCode)
		}
	}
	if raw == nil || !strings.EqualFold(resp.Header.Get("Upgrade"), "SPDY/3.1") || resp.Header.Get(httpstream.HeaderProtocolVersion) != protocol {
		resp.Body.Close()
		return nil, blocked("api", "API 未协商预期的 SPDY 协议。")
	}
	// Closing the TCP/TLS connection also interrupts an in-flight stream
	// creation, a blocked write, and a read from an unresponsive server.
	stream := &upgradedConn{Conn: raw, body: resp.Body}
	context.AfterFunc(p.ctx, func() { stream.Close() })
	conn, err := spdy.NewClientConnectionWithPings(stream, 15*time.Second)
	if err != nil {
		stream.Close()
		return nil, networkIssue(err)
	}
	return conn, nil
}

func streamInterrupted() *problem {
	return blocked("api", "会话连接中断，请重新打开。")
}

const terminalChunk = 16 << 10

type shellExit struct {
	Status, Reason, Message string
}

func (e shellExit) missing(candidate string) bool {
	if e.Status != "Failure" || e.Reason != "InternalError" || !strings.Contains(e.Message, "exec: ") {
		return false
	}
	// Match a runtime's launch error for this exact executable. A command
	// exit (including code 127), an arbitrary diagnostic and EOF are ambiguous.
	return strings.Contains(e.Message, "exec: "+strconv.Quote(candidate)+": stat "+candidate+": no such file or directory") ||
		strings.Contains(e.Message, "exec: "+strconv.Quote(candidate)+": executable file not found") ||
		strings.Contains(e.Message, "exec: "+strconv.Quote(candidate)+": not found")
}

// A user's shell startup files can print before the marker. Keep a bounded
// preamble and deliver it after ready. Only an empty EOF can signal absence.
func shellStartup(output io.Reader) (io.Reader, bool) {
	reader := bufio.NewReader(output)
	var preamble []byte
	marker := []byte(shellReadyMarker)
	for len(preamble) < terminalChunk {
		line, err := reader.ReadSlice('\n')
		preamble = append(preamble, line...)
		if err == nil {
			trimmed := bytes.TrimSuffix(bytes.TrimSuffix(preamble, []byte("\n")), []byte("\r"))
			if before, found := bytes.CutSuffix(trimmed, marker); found {
				return io.MultiReader(bytes.NewReader(before), reader), false
			}
		} else if err != bufio.ErrBufferFull {
			return nil, err == io.EOF && len(preamble) == 0
		}
	}
	return nil, false
}

func (p *podStream) shell(conn httpstream.Connection, candidate string, auto bool, ready func() bool, send func(streamEvent) bool) (bool, *problem) {
	// Kubernetes remotecommand v4 uses four streams for an interactive TTY;
	// stderr is multiplexed into stdout and "error" carries only exit status.
	streams := map[string]httpstream.Stream{}
	for _, kind := range []string{"error", "stdin", "stdout", "resize"} {
		h := http.Header{}
		h.Set("streamType", kind)
		stream, err := conn.CreateStream(h)
		if err != nil {
			return false, streamInterrupted()
		}
		streams[kind] = stream
	}
	exit := make(chan shellExit, 1)
	go func() {
		body, err := io.ReadAll(io.LimitReader(streams["error"], (32<<10)+1))
		var result shellExit
		if err != nil || len(body) > 32<<10 || json.Unmarshal(body, &result) != nil {
			result = shellExit{}
		}
		exit <- result
	}()
	waitExit := func() shellExit {
		select {
		case <-p.ctx.Done():
			return shellExit{}
		case result := <-exit:
			return result
		case <-time.After(5 * time.Second):
			return shellExit{}
		}
	}
	var output io.Reader = streams["stdout"]
	if auto {
		var empty bool
		output, empty = shellStartup(output)
		if empty && waitExit().missing(candidate) {
			return true, nil
		}
		if output == nil {
			return false, blocked("terminal", "无法确认容器 Shell 已启动。请检查容器状态后重新打开。")
		}
	}
	if !ready() {
		return false, nil
	}
	go p.writeTerminal(streams["stdin"], streams["resize"])
	if !p.terminalOutput(output, send) {
		return false, nil
	}
	switch waitExit().Status {
	case "Success":
		return false, nil
	case "Failure":
		return false, blocked("terminal", "终端退出异常，请检查容器是否运行并提供所选 Shell。")
	default:
		return false, streamInterrupted()
	}
}

func (p *podStream) writeTerminal(stdin, resize io.Writer) {
	sizes := json.NewEncoder(resize)
	for {
		var err error
		select {
		case <-p.ctx.Done():
			return
		case text := <-p.input:
			if p.ctx.Err() != nil || p.live.lifetime.Err() != nil {
				return
			}
			_, err = io.WriteString(stdin, text)
		case size := <-p.resize:
			err = sizes.Encode(size)
		}
		if err != nil {
			p.cancel(streamInterrupted())
			return
		}
	}
}

// Coalesce small PTY writes into short frames. At most eight chunks can wait
// for the gRPC consumer, then the reader applies backpressure to the Pod.
func (p *podStream) terminalOutput(r io.Reader, send func(streamEvent) bool) bool {
	packets := make(chan []byte, 8)
	go func() {
		defer close(packets)
		for {
			b := make([]byte, 8192)
			n, err := r.Read(b)
			if n > 0 {
				select {
				case packets <- b[:n]:
				case <-p.ctx.Done():
					return
				}
			}
			if err != nil {
				if err != io.EOF {
					p.cancel(streamInterrupted())
				}
				return
			}
		}
	}()
	pending := make([]byte, 0, terminalChunk+8192)
	flush := func(final bool) bool {
		n := min(len(pending), terminalChunk)
		if n == 0 {
			return true
		}
		// A terminal character can span network frames or a size boundary.
		if !final || n < len(pending) {
			i := n - 1
			for i > 0 && n-i < utf8.UTFMax && !utf8.RuneStart(pending[i]) {
				i--
			}
			if !utf8.FullRune(pending[i:n]) {
				n = i
			}
		}
		if n > 0 {
			if p.ctx.Err() != nil || !send(streamEvent{State: "output", Text: string(pending[:n])}) {
				return false
			}
			pending = pending[:copy(pending, pending[n:])]
		}
		return true
	}
	var delay <-chan time.Time
	for {
		select {
		case <-p.ctx.Done():
			return false
		case b, open := <-packets:
			if !open {
				for len(pending) > 0 {
					if !flush(true) {
						return false
					}
				}
				return true
			}
			pending = append(pending, b...)
			if len(pending) >= terminalChunk && !flush(false) {
				return false
			}
			if delay == nil {
				delay = time.After(16 * time.Millisecond)
			}
		case <-delay:
			if !flush(false) {
				return false
			}
			delay = nil
		}
	}
}

func (p *podStream) forward(conn httpstream.Connection, local, remote int, ready func(int) bool) *problem {
	// Bind one IPv4 loopback address. No host parameter, LAN fallback,
	// privileged helper, automatic reconnect or replacement listener.
	listener, err := net.ListenTCP("tcp4", &net.TCPAddr{IP: net.IPv4(127, 0, 0, 1), Port: local})
	if err != nil {
		return blocked("forward", "无法监听 127.0.0.1 上的本地端口，请检查权限或端口占用。")
	}
	defer listener.Close()
	stop := context.AfterFunc(p.ctx, func() { listener.Close() })
	defer stop()
	go func() {
		select {
		case <-p.ctx.Done():
		case <-conn.CloseChan():
			p.cancel(streamInterrupted())
		}
	}()
	if !ready(listener.Addr().(*net.TCPAddr).Port) {
		return nil
	}
	slots := make(chan struct{}, 32)
	for id := uint64(0); ; id++ {
		localConn, err := listener.AcceptTCP()
		if err != nil {
			if p.ctx.Err() != nil {
				return nil
			}
			return blocked("forward", "本地端口已停止监听。")
		}
		select {
		case slots <- struct{}{}:
			go func() {
				defer func() { <-slots }()
				p.forwardClient(conn, localConn, remote, id)
			}()
		default:
			localConn.Close()
		}
	}
}

// Each local TCP connection gets one error/data pair on the single upgraded
// Pod connection. Canceling the subscription closes accepted sockets as well
// as the listener. Never propagate remote error bodies to the UI or stderr.
func (p *podStream) forwardClient(conn httpstream.Connection, local net.Conn, port int, id uint64) {
	stop := context.AfterFunc(p.ctx, func() { local.Close() })
	defer stop()
	defer local.Close()
	if p.ctx.Err() != nil || p.live.lifetime.Err() != nil {
		return
	}
	create := func(kind string) (httpstream.Stream, error) {
		h := http.Header{}
		h.Set("streamType", kind)
		h.Set("port", strconv.Itoa(port))
		h.Set("requestID", strconv.FormatUint(id, 10))
		return conn.CreateStream(h)
	}
	errs, err := create("error")
	if err != nil {
		p.cancel(streamInterrupted())
		return
	}
	defer conn.RemoveStreams(errs)
	defer errs.Reset()
	errs.Close()
	data, err := create("data")
	if err != nil {
		p.cancel(streamInterrupted())
		return
	}
	defer conn.RemoveStreams(data)
	defer data.Reset()
	result := make(chan bool, 1)
	go func() {
		var b [1]byte
		n, err := errs.Read(b[:])
		ok := n == 0 && err == io.EOF
		if !ok {
			p.cancel(blocked("forward", "Pod 无法连接目标端口，请检查端口和容器内的服务。"))
		}
		result <- ok
	}()
	go func() {
		_, err := io.Copy(data, local)
		data.Close()
		if err != nil {
			data.Reset()
		}
	}()
	io.Copy(local, data)
	data.Reset()
	select {
	case <-p.ctx.Done():
	case <-result:
	case <-time.After(5 * time.Second):
	}
}
