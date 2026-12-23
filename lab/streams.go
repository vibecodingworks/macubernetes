//go:build streamtest

package main

import (
	"fmt"
	"io"
	"net/http"
	"strings"
	"time"

	"github.com/gorilla/websocket"
	"k8s.io/client-go/tools/portforward"
	"k8s.io/streaming/pkg/httpstream"
	"k8s.io/streaming/pkg/httpstream/spdy"
)

func init() { streamTest = syntheticStreams }

// The fixture never runs commands and never dials a supplied port. Only the
// protocol upgrade and the request/response channels are real.
func syntheticStreams(w http.ResponseWriter, r *http.Request) {
	execStream := strings.HasSuffix(r.URL.Path, "/exec")
	protocol := "portforward.k8s.io"
	if execStream {
		if r.URL.Query().Get("command") != "kh-smoke" {
			http.Error(w, "unknown fixture", 400)
			return
		}
		protocol = "v4.channel.k8s.io"
	}
	type incoming struct {
		httpstream.Stream
		ack <-chan struct{}
	}
	streams := make(chan incoming, 2)
	onStream := func(s httpstream.Stream, ack <-chan struct{}) error {
		select {
		case streams <- incoming{s, ack}:
			return nil
		default:
			return fmt.Errorf("too many streams")
		}
	}
	var conn httpstream.Connection
	if websocket.IsWebSocketUpgrade(r) {
		protocol = "SPDY/3.1+portforward.k8s.io"
		if execStream {
			protocol = "v5.channel.k8s.io"
		}
		u := websocket.Upgrader{Subprotocols: []string{protocol}, HandshakeTimeout: 3 * time.Second}
		ws, err := u.Upgrade(w, r, nil)
		if err != nil {
			return
		}
		defer ws.Close()
		if ws.Subprotocol() != protocol {
			return
		}
		if execStream {
			ws.WriteMessage(websocket.BinaryMessage, append([]byte{1}, []byte("fixture stdout\n")...))
			ws.WriteMessage(websocket.BinaryMessage, append([]byte{3}, []byte(`{"kind":"Status","apiVersion":"v1","status":"Success"}`)...))
			ws.WriteControl(websocket.CloseMessage, websocket.FormatCloseMessage(websocket.CloseNormalClosure, ""), time.Now().Add(time.Second))
			return
		}
		conn, err = spdy.NewServerConnection(portforward.NewTunnelingConnection("fixture", ws), onStream)
		if err != nil {
			return
		}
	} else {
		if _, err := httpstream.Handshake(r, w, []string{protocol}); err != nil {
			return
		}
		conn = spdy.NewResponseUpgrader().UpgradeResponse(w, r, onStream)
	}
	if conn == nil {
		return
	}
	defer conn.Close()
	conn.SetIdleTimeout(5 * time.Second)
	received := make(map[string]httpstream.Stream)
	for len(received) < 2 {
		select {
		case <-conn.CloseChan():
			return
		case s := <-streams:
			select {
			case <-conn.CloseChan():
				return
			case <-s.ack:
			}
			kind := s.Headers().Get("streamType")
			if !execStream && s.Headers().Get("port") != "8080" {
				return
			}
			received[kind] = s
		}
	}
	status := received["error"]
	if status == nil {
		return
	}
	if execStream {
		out := received["stdout"]
		if out == nil {
			return
		}
		io.WriteString(out, "fixture stdout\n")
		out.Close()
		io.WriteString(status, `{"kind":"Status","apiVersion":"v1","status":"Success"}`)
	} else {
		data := received["data"]
		if data == nil {
			return
		}
		buf := make([]byte, 4)
		if _, err := io.ReadFull(data, buf); err != nil || string(buf) != "ping" {
			return
		}
		io.WriteString(data, "pong")
		data.Close()
	}
	status.Close()
	<-conn.CloseChan()
}
