package main

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"strings"
	"testing"
	"time"

	"github.com/vibecodingworks/macubernetes/engine/pb"
)

// Exercise the untagged fixture via a separate engine process and the same
// Unix socket used by the UI. Keep both clusters' streams live during a real
// API timeout; the unaffected cluster must remain interactive throughout.
type demoStreams struct {
	client            engineClient
	id                string
	terminal, forward pb.Engine_SubscribeClient
	address           string
}

type demoEvent struct {
	State, StreamID, Text, Error string
	LocalPort                    int
}

func receiveDemo(t *testing.T, s pb.Engine_SubscribeClient, id, state string) demoEvent {
	t.Helper()
	m, err := s.Recv()
	if err != nil {
		t.Fatal(id, err)
	}
	var e demoEvent
	if json.Unmarshal([]byte(m.Payload), &e) != nil || e.StreamID != id || e.State != state {
		t.Fatalf("expected %s/%s, got %+v", id, state, e)
	}
	return e
}

func (c engineClient) openDemo(t *testing.T, ctx context.Context, p obj, rows []pod) demoStreams {
	t.Helper()
	var gateway pod
	for _, row := range rows {
		if strings.HasPrefix(row.Name, "api-gateway-") {
			gateway = row
			break
		}
	}
	if gateway.UID == "" {
		t.Fatal("gateway Pod missing")
	}
	d := demoStreams{id: p["id"].(string), client: c}
	open := func(command string) pb.Engine_SubscribeClient {
		t.Helper()
		q := obj{"profile": p, "streamID": d.id + command, "namespace": gateway.Namespace, "name": gateway.Name, "uid": gateway.UID}
		if command == "terminal" {
			q["container"], q["shell"] = "api-gateway", "/bin/bash"
		} else {
			q["remotePort"] = 8080
		}
		b, err := json.Marshal(q)
		if err != nil {
			t.Fatal(err)
		}
		s, err := c.Subscribe(ctx, &pb.Request{Token: c.token, Command: command, Payload: string(b)})
		if err != nil {
			t.Fatal(err)
		}
		e := receiveDemo(t, s, d.id+command, "ready")
		if command == "forward" {
			if e.LocalPort <= 0 {
				t.Fatal("missing ephemeral local port")
			}
			d.address = fmt.Sprintf("127.0.0.1:%d", e.LocalPort)
		}
		return s
	}
	d.terminal = open("terminal")
	d.forward = open("forward")
	d.exercise(t)
	return d
}

func (d demoStreams) exercise(t *testing.T) {
	t.Helper()
	id := d.id + "terminal"
	msg := d.client.call(t, "terminalInput", obj{"streamID": id, "text": "pwd\r"}, 2*time.Second)
	var reply demoEvent
	if json.Unmarshal([]byte(msg), &reply) != nil || reply.State != "ok" || reply.StreamID != id {
		t.Fatalf("terminalInput: %+v", reply)
	}
	var output strings.Builder
	for !strings.Contains(output.String(), "/workspace\r\n$ ") {
		output.WriteString(receiveDemo(t, d.terminal, id, "output").Text)
	}
	conn, err := net.DialTimeout("tcp4", d.address, time.Second)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	conn.SetDeadline(time.Now().Add(3 * time.Second))
	if _, err := io.WriteString(conn, "GET / HTTP/1.1\r\nHost: localhost\r\n\r\n"); err != nil {
		t.Fatal(err)
	}
	body, err := io.ReadAll(io.LimitReader(conn, 1024))
	if err != nil || !strings.HasPrefix(string(body), "HTTP/1.1 200 OK\r\n") || !strings.HasSuffix(string(body), "\r\n\r\nMacubernetes Lab\n") {
		t.Fatal("incorrect HTTP response over forwarded connection", err)
	}
}

func (d demoStreams) disconnected(t *testing.T) {
	t.Helper()
	receiveDemo(t, d.terminal, d.id+"terminal", "error")
	receiveDemo(t, d.forward, d.id+"forward", "error")
	if conn, err := net.DialTimeout("tcp4", d.address, time.Second); err == nil {
		conn.Close()
		t.Fatal("listener remained active after loss of API session")
	}
}
