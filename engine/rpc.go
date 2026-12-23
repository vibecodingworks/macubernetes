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
	recent      [64]subscriptionOrder
	recentIndex int
	runtimeDir  string
	contexts    map[string]*contextHandle
	stopping    bool
	streams     map[string]*podStream
	podRPCs     int
	mutations   map[string]mutationPlan
	secretPlans map[string]secretReceipt
	secretBusy  int
}
type subscription struct {
	generation uint64
	sequence   uint64
	cancel     context.CancelFunc
	done       chan struct{}
	live       *activeClient
}

type subscriptionOrder struct {
	id       string
	sequence uint64
}

// Called with mu held. The GUI assigns numbers before decrypting or sending
// the profile. A delayed request can arrive even after its successor stopped.
func (s *server) staleSubscription(id string, sequence uint64) bool {
	if sequence == 0 { // Legacy callers replace subscriptions in arrival order.
		return false
	}
	if s.active[id].sequence >= sequence {
		return true
	}
	for _, entry := range s.recent {
		if entry.id == id && entry.sequence >= sequence {
			return true
		}
	}
	return false
}

// Do not replace the active slot until its worker has actually finished.
// Several retries can wait for the same cleanup. Recheck ordering under the
// lock after each wakeup, including after a canceled or timed-out retry.
func (s *server) claimSubscription(ctx context.Context, cancel context.CancelFunc, id string, sequence uint64) (subscription, error) {
	var deadline <-chan time.Time
	for {
		s.mu.Lock()
		if err := ctx.Err(); err != nil {
			s.mu.Unlock()
			return subscription{}, err
		}
		if s.staleSubscription(id, sequence) {
			s.mu.Unlock()
			return subscription{}, status.Error(codes.Canceled, "连接请求已被更新的请求取代")
		}
		old := s.active[id]
		if old.cancel == nil {
			s.next++
			sub := subscription{generation: s.next, sequence: sequence, cancel: cancel, done: make(chan struct{})}
			s.active[id] = sub
			s.mu.Unlock()
			return sub, nil
		}
		s.mu.Unlock()
		old.cancel()
		if deadline == nil {
			deadline = time.After(4 * time.Second)
		}
		select {
		case <-old.done:
		case <-ctx.Done():
			return subscription{}, ctx.Err()
		case <-deadline:
			return subscription{}, status.Error(codes.Unavailable, "上次连接仍在清理")
		}
	}
}

func (s *server) releaseSubscription(id string, sub subscription) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.active[id].generation == sub.generation {
		delete(s.active, id)
		if sub.sequence != 0 {
			// Bounded history for closed profiles, without retaining credentials.
			s.recent[s.recentIndex] = subscriptionOrder{id, sub.sequence}
			s.recentIndex = (s.recentIndex + 1) % len(s.recent)
		}
	}
	close(sub.done)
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
	case "nodeIdentity":
		var query readQuery
		if json.Unmarshal([]byte(q.Payload), &query) != nil {
			return nil, status.Error(codes.InvalidArgument, "Invalid node identity")
		}
		return payload(s.nodeIdentity(ctx, query), nil)
	case "customResourceList", "customResourceDocument":
		var query customResourceQuery
		if json.Unmarshal([]byte(q.Payload), &query) != nil {
			return nil, status.Error(codes.InvalidArgument, "Invalid custom resource request")
		}
		if q.Command == "customResourceList" {
			return payload(s.customResourceList(ctx, query), nil)
		}
		return payload(s.customResourceDocument(ctx, query), nil)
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

const streamDeliveryTimeout = 3 * time.Second

func (s *server) Subscribe(q *pb.Request, stream pb.Engine_SubscribeServer) error {
	if err := s.authorize(q); err != nil {
		return err
	}
	if q.Command == "followLogs" || q.Command == "terminal" || q.Command == "forward" || q.Command == "nodeShell" {
		// An RPC blocked on a client's flow-control window can outlive
		// its upstream session, even when sending the last status frame.
		// Allow one full set to drain without admitting unlimited retries.
		s.mu.Lock()
		if s.podRPCs >= 2*maxPodStreams {
			s.mu.Unlock()
			return status.Error(codes.ResourceExhausted, "仍有会话正在关闭，请稍后重试。")
		}
		s.podRPCs++
		s.mu.Unlock()
		defer func() {
			s.mu.Lock()
			s.podRPCs--
			s.mu.Unlock()
		}()
		if q.Command == "followLogs" {
			return s.subscribeLogs(q, stream)
		}
		return s.subscribePod(q, stream)
	}
	if q.Command != "subscribe" && q.Command != "" {
		return status.Error(codes.Unimplemented, "Unknown subscription")
	}
	// Ordering belongs to this subscription only. Other RPCs must still match
	// its unmodified profile when borrowing the online Kubernetes client.
	var request struct {
		Profile
		Sequence uint64 `json:"subscriptionSequence"`
	}
	if err := json.Unmarshal([]byte(q.Payload), &request); err != nil || request.ID == "" {
		return status.Error(codes.InvalidArgument, "Invalid profile")
	}
	p := request.Profile
	ctx, cancel := context.WithCancel(stream.Context())
	defer cancel()
	sub, err := s.claimSubscription(ctx, cancel, p.ID, request.Sequence)
	if err != nil {
		return err
	}
	// Send can wait for the peer's flow-control window even after our child
	// context is canceled. Keep one sender and at most one event in flight.
	// The worker can abandon either wait to tear down its own SSH and API.
	events := make(chan Event)
	delivered := make(chan struct{})
	send := func(e Event) {
		select {
		case events <- e:
		case <-ctx.Done():
			return
		}
		select {
		case <-delivered:
		case <-ctx.Done():
		case <-time.After(streamDeliveryTimeout):
			// While publishing, the worker cannot drain Watch or health
			// failures. Stop lending this client even if the peer neither
			// reads nor cancels. Only the RPC handler may finish Send.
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
	go func() {
		defer close(events)
		defer s.releaseSubscription(p.ID, sub)
		worker.run(ctx)
	}()
	for e := range events {
		if err := ctx.Err(); err != nil {
			return err
		}
		msg, err := payload(e, nil)
		if err != nil {
			return err
		}
		if err := stream.Send(msg); err != nil {
			return err
		}
		select {
		case delivered <- struct{}{}:
		case <-ctx.Done():
			return ctx.Err()
		}
	}
	return nil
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
