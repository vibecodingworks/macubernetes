package main

import (
	"bufio"
	"fmt"
	"io"
	"net/http"
	"slices"
	"strings"
	"time"

	"k8s.io/streaming/pkg/httpstream"
	"k8s.io/streaming/pkg/httpstream/spdy"
)

const successStatus = `{"kind":"Status","apiVersion":"v1","status":"Success"}`

// Only the separate transport regression build includes WebSocket support.
var testWebsocket func(http.ResponseWriter, *http.Request, bool, httpstream.NewStreamHandler) httpstream.Connection

type incoming struct {
	httpstream.Stream
	ack <-chan struct{}
}

// Only accept generated Pod identities and the fixture protocols. No shell,
// command interpreter, subprocess or network dial is used for their contents.
func (l *lab) syntheticStreams(id string, w http.ResponseWriter, r *http.Request, status func(int, string)) {
	parts := strings.Split(strings.Trim(r.URL.Path, "/"), "/")
	if len(parts) != 7 || parts[0] != "api" || parts[1] != "v1" || parts[2] != "namespaces" || parts[4] != "pods" {
		status(http.StatusNotFound, "NotFound")
		return
	}
	isExec := parts[6] == "exec"
	nodeShell := isExec && l.nodeShellPod(id, parts[3], parts[5]) != nil
	known := nodeShell
	for i := 0; !known && i < l.n; i++ {
		if podNamespace(i) == parts[3] && podName(id, i) == parts[5] {
			known = true
			break
		}
	}
	if !known {
		status(http.StatusNotFound, "NotFound")
		return
	}
	if l.modeFor(id) == "streams-forbidden" {
		status(http.StatusForbidden, "Forbidden")
		return
	}
	// Mark before sending HTTP 101 so the client's second identity check
	// deterministically sees a replacement, even on the fastest loopback.
	if l.modeFor(id) == "replaced-during-stream" {
		l.replaced.Store(parts[5])
	}
	protocol := "portforward.k8s.io"
	terminal := false
	auto, missing := false, false
	if isExec {
		q := r.URL.Query()
		cmd := q.Get("command")
		args := q["command"]
		if nodeShell {
			if q.Get("container") != "node-shell" || !slices.Equal(args, labNodeShellCommand) {
				status(http.StatusBadRequest, "UnsupportedLabCommand")
				return
			}
			terminal, auto = true, true
		} else {
			terminal = cmd == "/bin/sh" || cmd == "/bin/bash" || cmd == "/bin/ash"
			wrapper := []string{cmd}
			if cmd == "/bin/bash" {
				wrapper = append(wrapper, "-p")
			}
			auto = terminal && slices.Equal(args, append(wrapper, "-c", `printf '%s\n' MACUBERNETES_SHELL_READY; exec "$0" -i`, cmd))
			if (!auto && len(args) != 1) || (!terminal && cmd != "kh-smoke") {
				status(http.StatusBadRequest, "UnsupportedLabCommand")
				return
			}
			missing = auto && q.Get("container") == "proxy" && cmd != "/bin/ash"
		}
		if terminal && (q.Get("tty") != "true" || q.Get("stdin") != "true" || q.Get("stdout") != "true") {
			status(http.StatusBadRequest, "UnsupportedLabCommand")
			return
		}
		protocol = "v4.channel.k8s.io"
	}
	streams := make(chan incoming, 16)
	onStream := func(s httpstream.Stream, ack <-chan struct{}) error {
		select {
		case streams <- incoming{s, ack}:
			return nil
		default:
			return fmt.Errorf("lab stream queue full")
		}
	}
	var conn httpstream.Connection
	switch {
	case testWebsocket != nil && !terminal && strings.EqualFold(r.Header.Get("Upgrade"), "websocket"):
		conn = testWebsocket(w, r, isExec, onStream)
	case r.Method == http.MethodPost:
		if _, err := httpstream.Handshake(r, w, []string{protocol}); err != nil {
			return
		}
		conn = spdy.NewResponseUpgrader().UpgradeResponse(w, r, onStream)
	default:
		status(http.StatusMethodNotAllowed, "MethodNotAllowed")
		return
	}
	if conn == nil {
		return
	}
	defer conn.Close()
	conn.SetIdleTimeout(2 * time.Minute)
	if isExec {
		runLabExec(conn, streams, terminal, auto, missing, r.URL.Query().Get("command"))
	} else {
		runLabForward(conn, streams)
	}
}

// The peer must receive the stream acknowledgment before we write any data.
func receiveStream(conn httpstream.Connection, streams <-chan incoming) httpstream.Stream {
	select {
	case <-conn.CloseChan():
		return nil
	case s := <-streams:
		select {
		case <-conn.CloseChan():
			return nil
		case <-s.ack:
			return s.Stream
		}
	}
}

func runLabExec(conn httpstream.Connection, streams <-chan incoming, terminal, auto, missing bool, executable string) {
	count := 2
	if terminal {
		count = 4
	}
	received := make(map[string]httpstream.Stream)
	for len(received) < count {
		s := receiveStream(conn, streams)
		if s == nil {
			return
		}
		k := s.Headers().Get("streamType")
		if received[k] != nil {
			return
		}
		received[k] = s
	}
	out, errs := received["stdout"], received["error"]
	if out == nil || errs == nil {
		return
	}
	if terminal && !missing {
		in, resize := received["stdin"], received["resize"]
		if in == nil || resize == nil {
			return
		}
		go io.Copy(io.Discard, resize)
		if auto {
			if executable == "/bin/bash" {
				io.WriteString(out, "Lab shell startup\r\n")
			}
			io.WriteString(out, "MACUBERNETES_SHELL_READY\r\n")
		}
		simulatedShell(in, out)
	} else if !terminal {
		io.WriteString(out, "fixture stdout\n")
	}
	out.Close()
	if missing {
		fmt.Fprintf(errs, `{"kind":"Status","apiVersion":"v1","status":"Failure","reason":"InternalError","message":%q,"code":500}`,
			fmt.Sprintf("exec: %q: stat %s: no such file or directory", executable, executable))
	} else {
		io.WriteString(errs, successStatus)
	}
	errs.Close()
	select {
	case <-conn.CloseChan():
	case <-time.After(3 * time.Second):
	}
}

// Interpret only complete, literal demo words and basic terminal editing.
// Never evaluate input, expand variables or pass bytes to a local program.
func simulatedShell(in io.Reader, out io.Writer) {
	reader := bufio.NewReader(in)
	if _, err := io.WriteString(out, "Macubernetes Lab · simulated shell\r\n$ "); err != nil {
		return
	}
	line := make([]byte, 0, 256)
	afterCR, overflow := false, false
	for {
		c, err := reader.ReadByte()
		if err != nil {
			return
		}
		if c == '\n' && afterCR {
			afterCR = false
			continue
		}
		afterCR = c == '\r'
		var reply string
		switch c {
		case 4:
			io.WriteString(out, "\r\nlogout\r\n")
			return
		case 3:
			line = line[:0]
			overflow = false
			reply = "^C\r\n$ "
		case 8, 127:
			if len(line) > 0 && !overflow {
				line = line[:len(line)-1]
				reply = "\b \b"
			}
		case '\r', '\n':
			command := strings.TrimSpace(string(line))
			if overflow {
				command = "*"
			}
			line = line[:0]
			overflow = false
			reply = "\r\n"
			switch command {
			case "":
			case "exit":
				io.WriteString(out, "\r\nlogout\r\n")
				return
			case "hello":
				reply += "Hello from Macubernetes Lab\r\n"
			case "pwd":
				reply += "/workspace\r\n"
			case "whoami":
				reply += "lab\r\n"
			case "help":
				reply += "hello   pwd   whoami   exit\r\n"
			default:
				reply += "Simulated shell. Type help for demo commands.\r\n"
			}
			reply += "$ "
		default:
			if c < 32 || c > 126 {
				continue
			}
			if len(line) >= cap(line) {
				overflow = true
				continue
			}
			line = append(line, c)
			reply = string(c)
		}
		if reply != "" {
			if _, err := io.WriteString(out, reply); err != nil {
				return
			}
		}
	}
}

func runLabForward(conn httpstream.Connection, streams <-chan incoming) {
	// OpenSSH and client-go handle the network. We only answer pairs of
	// streams identified by request ID; several local clients may share a tunnel.
	pending := map[string]httpstream.Stream{}
	busy := make(chan struct{}, 8)
	for {
		s := receiveStream(conn, streams)
		if s == nil {
			return
		}
		h := s.Headers()
		key := h.Get("requestID")
		switch h.Get("streamType") {
		case "error":
			if pending[key] != nil || len(pending) >= 8 {
				return
			}
			pending[key] = s
		case "data":
			errs := pending[key]
			if errs == nil {
				return
			}
			delete(pending, key)
			select {
			case busy <- struct{}{}:
			default:
				return
			}
			go func(data, errs httpstream.Stream) {
				defer func() { <-busy }()
				defer conn.RemoveStreams(data, errs)
				defer errs.Close()
				defer data.Close()
				if data.Headers().Get("port") != "8080" || errs.Headers().Get("port") != "8080" {
					io.WriteString(errs, "Macubernetes Lab accepts port 8080 only")
					return
				}
				answerLabPort(data)
			}(s, errs)
		default:
			return
		}
	}
}

func answerLabPort(data io.ReadWriter) {
	var prefix [4]byte
	if _, err := io.ReadFull(data, prefix[:]); err != nil {
		return
	}
	switch string(prefix[:]) {
	case "ping":
		io.WriteString(data, "pong")
	case "GET ":
		headers := bufio.NewReader(io.LimitReader(data, 8192))
		for {
			line, err := headers.ReadString('\n')
			if err != nil {
				return
			}
			if line == "\r\n" || line == "\n" {
				break
			}
		}
		const body = "Macubernetes Lab\n"
		fmt.Fprintf(data, "HTTP/1.1 200 OK\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s", len(body), body)
	}
}
