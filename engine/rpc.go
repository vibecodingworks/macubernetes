package main

import (
	"bufio"
	"context"
	"crypto/subtle"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"net"
	"os"
	"os/signal"
	"path/filepath"
	"regexp"
	"sync"
	"syscall"
	"time"

	"github.com/vibecodingworks/macubernetes/engine/pb"
	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
)

type server struct {
	pb.UnimplementedEngineServer
	token       string
	mu          sync.Mutex
	next        uint64
	active      map[string]subscription
	runtimeDir  string
	contexts    map[string]*contextHandle
	stopping    bool
	streams     map[string]*podStream
	mutations   map[string]mutationPlan
	secretPlans map[string]secretReceipt
	secretBusy  int
}
type subscription struct {
	generation uint64
	cancel     context.CancelFunc
	done       chan struct{}
	live       *activeClient
}

func (s *server) authorize(q *pb.Request) error {
	if subtle.ConstantTimeCompare([]byte(s.token), []byte(q.Token)) != 1 {
		return status.Error(codes.Unauthenticated, "Invalid session")
	}
	return nil
}
func payload(x any, err error) (*pb.Response, error) {
	if err != nil {
		return &pb.Response{Error: err.Error()}, nil
	}
	b, err := json.Marshal(x)
	if err != nil {
		return nil, status.Error(codes.Internal, "Cannot encode response")
	}
	return &pb.Response{Payload: string(b)}, nil
}
func (s *server) Call(ctx context.Context, q *pb.Request) (*pb.Response, error) {
	if err := s.authorize(q); err != nil {
		return nil, err
	}
	if q.Command == "discover" {
		return payload(discover(ctx))
	}
	if q.Command == "ping" {
		return &pb.Response{Payload: "pong"}, nil
	}
	switch q.Command {
	case "openContext", "closeContext":
		return payload(s.contextRPC(ctx, q.Command, q.Payload), nil)
	case "lintYAML":
		return payload(lintYAML(ctx, q.Payload), nil)
	case "secretKeys", "previewSecret", "commitSecret", "checkSecret":
		return payload(s.opaque(ctx, q.Command, q.Payload), nil)
	case "helm", "secrets", "revealSecret":
		return payload(s.extras(ctx, q.Command, q.Payload), nil)
	case "editDocument", "previewMutation", "commitMutation", "checkMutation":
		var request mutationRequest
		if json.Unmarshal([]byte(q.Payload), &request) != nil {
			return nil, status.Error(codes.InvalidArgument, "Invalid workload change")
		}
		return payload(s.mutate(ctx, q.Command, request), nil)
	case "terminalInput", "terminalResize", "streamClose":
		return s.streamControl(ctx, q)
	case "catalog", "document", "podLogs":
		var query readQuery
		if json.Unmarshal([]byte(q.Payload), &query) != nil {
			return nil, status.Error(codes.InvalidArgument, "Invalid resource request")
		}
		if q.Command == "catalog" {
			return payload(s.catalog(ctx, query), nil)
		}
		return payload(s.readText(ctx, query, q.Command == "podLogs"), nil)
	}
	var p Profile
	if err := json.Unmarshal([]byte(q.Payload), &p); err != nil {
		return nil, status.Error(codes.InvalidArgument, "Invalid profile")
	}
	switch q.Command {
	case "nodes", "namespaces":
		return payload(s.resources(ctx, p, q.Command), nil)
	case "inspect":
		return payload(Inspect(p))
	case "test":
		probe, cancel := context.WithTimeout(ctx, 23*time.Second)
		defer cancel()
		var last Event
		RunSession(probe, p, func(e Event) {
			if probe.Err() != nil {
				return
			}
			last = e
			switch e.State {
			case "online", "retrying", "blocked":
				cancel()
			}
		})
		if last.State != "online" && last.State != "retrying" && last.State != "blocked" {
			return &pb.Response{Error: "测试超时或已取消"}, nil
		}
		last.Pods = nil
		return payload(last, nil)
	default:
		return nil, status.Error(codes.Unimplemented, "Unknown command")
	}
}
func (s *server) Subscribe(q *pb.Request, stream pb.Engine_SubscribeServer) error {
	if err := s.authorize(q); err != nil {
		return err
	}
	if q.Command == "followLogs" {
		return s.subscribeLogs(q, stream)
	}
	if q.Command == "terminal" || q.Command == "forward" {
		return s.subscribePod(q, stream)
	}
	if q.Command != "subscribe" && q.Command != "" {
		return status.Error(codes.Unimplemented, "Unknown subscription")
	}
	var p Profile
	if err := json.Unmarshal([]byte(q.Payload), &p); err != nil || p.ID == "" {
		return status.Error(codes.InvalidArgument, "Invalid profile")
	}
	ctx, cancel := context.WithCancel(stream.Context())
	s.mu.Lock()
	old := s.active[p.ID]
	s.next++
	sub := subscription{generation: s.next, cancel: cancel, done: make(chan struct{})}
	s.active[p.ID] = sub
	s.mu.Unlock()
	defer func() {
		cancel()
		s.mu.Lock()
		if s.active[p.ID].generation == sub.generation {
			delete(s.active, p.ID)
		}
		s.mu.Unlock()
		close(sub.done)
	}()
	if old.cancel != nil {
		old.cancel()
		select {
		case <-old.done:
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(4 * time.Second):
			return status.Error(codes.Unavailable, "上次连接仍在清理")
		}
	}
	var sendErr error
	send := func(e Event) {
		if ctx.Err() != nil {
			return
		}
		b, err := payload(e, nil)
		if err == nil {
			err = stream.Send(b)
		}
		if err != nil {
			sendErr = err
			cancel()
		}
	}
	// The server owns the active map, while the subscription goroutine owns
	// each client's lifetime. Replacements can never republish an old client.
	expose := func(client *activeClient) {
		s.mu.Lock()
		defer s.mu.Unlock()
		if current := s.active[p.ID]; current.generation == sub.generation {
			current.live = client
			s.active[p.ID] = current
		}
	}
	worker := session{p: p, emit: send, expose: expose, changed: s.podChanged}
	worker.run(ctx)
	return sendErr
}
func serve() error {
	socket := flag.String("socket", "", "Private Unix socket path")
	flag.Parse()
	if *socket == "" {
		return errors.New("missing socket path")
	}
	dir := filepath.Dir(*socket)
	info, err := os.Lstat(dir)
	if err != nil || !info.IsDir() || info.Mode().Perm()&0077 != 0 || info.Sys().(*syscall.Stat_t).Uid != uint32(os.Getuid()) {
		return errors.New("invalid runtime directory")
	}
	r := bufio.NewReader(os.Stdin)
	line, err := r.ReadString('\n')
	if err != nil || len(line) < 33 {
		return errors.New("missing launch credentials")
	}
	l, err := net.Listen("unix", *socket)
	if err != nil {
		return err
	}
	defer releaseRuntimeDirectory(*socket, info)
	defer l.Close()
	if err := os.Chmod(*socket, 0600); err != nil {
		return err
	}
	defer os.Remove(*socket)
	g := grpc.NewServer(grpc.MaxSendMsgSize(32<<20), grpc.MaxRecvMsgSize(16<<20))
	srv := &server{token: line[:len(line)-1], active: make(map[string]subscription), runtimeDir: dir}
	defer srv.stopContexts()
	pb.RegisterEngineServer(g, srv)
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	go func() { _, _ = io.Copy(io.Discard, r); stop() }()
	quit := make(chan error, 1)
	go func() { quit <- g.Serve(l) }()
	select {
	case err := <-quit:
		return err
	case <-ctx.Done():
	}
	srv.mu.Lock()
	for _, a := range srv.active {
		a.cancel()
	}
	for _, stream := range srv.streams {
		stream.cancel(nil)
	}
	srv.mu.Unlock()
	srv.stopContexts()
	done := make(chan struct{})
	go func() { g.GracefulStop(); close(done) }()
	select {
	case <-done:
	case <-time.After(1800 * time.Millisecond):
		g.Stop()
	}
	return nil
}
func main() {
	if err := serve(); err != nil {
		fmt.Fprintln(os.Stderr, "engine:", err)
		os.Exit(1)
	}
}

// A disconnected GUI cannot reap its empty runtime directory. Only remove
// the directory created for this exact socket, never an arbitrary parent.
func releaseRuntimeDirectory(socket string, first os.FileInfo) {
	if !regexp.MustCompile(`^/tmp/kh-[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}/rpc$`).MatchString(socket) {
		return
	}
	dir := filepath.Dir(socket)
	if info, err := os.Lstat(dir); err == nil && info.IsDir() && os.SameFile(first, info) {
		_ = syscall.Rmdir(dir)
	}
}
