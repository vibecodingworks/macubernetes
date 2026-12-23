package main

import (
	"context"
	"errors"
	"math/rand/v2"
	"slices"
	"time"
)

type session struct {
	p               Profile
	emit            func(Event)
	expose          func(*activeClient)
	changed         func(*activeClient, Pod, bool)
	tunnel          *tunnel
	destination     string
	server, version string
	credentialScope string
	onlineSince     time.Time
}

func (s *session) report(state, stage, message string, retry int, pods []Pod) {
	s.emit(Event{State: state, Stage: stage, Message: message, Retry: retry, Pods: pods,
		Server: s.server, Version: s.version, CredentialScope: s.credentialScope})
}
func (s *session) closeTunnel() {
	if s.tunnel != nil {
		s.tunnel.close()
		s.tunnel = nil
	}
}
func (s *session) tunnelProblem(ctx context.Context, bad *problem) *problem {
	if t := s.tunnel; t != nil && !bad.fatal {
		// The HTTP watch socket can close before the SSH guard reaps ssh.
		// Allow a short grace period to identify that as a tunnel failure.
		select {
		case <-t.done:
			return t.diagnose()
		case <-ctx.Done():
			return bad
		case <-time.After(120 * time.Millisecond):
		}
		if t.log.has("connect failed", "open failed") {
			return t.diagnose()
		}
	}
	return bad
}

// Only this goroutine publishes events or owns the tunnel. Each connection
// attempt has an independent transport and bounded, cancellation-aware feeds.
func RunSession(ctx context.Context, p Profile, emit func(Event)) {
	s := session{p: p, emit: emit}
	s.run(ctx)
}

func (s *session) run(ctx context.Context) {
	defer s.closeTunnel()
	backoff := 1
	retryingSSH := false
	for ctx.Err() == nil {
		s.onlineSince = time.Time{}
		s.report("connecting", "config", "正在读取所选 context。", 0, nil)
		bad := s.attempt(ctx)
		if ctx.Err() != nil {
			return
		}
		if bad == nil {
			backoff = 1
			continue
		} // scheduled credential refresh
		bad = s.tunnelProblem(ctx, bad)
		if ctx.Err() != nil {
			return
		}
		if bad.fatal {
			var clear []Pod
			if bad.stage == "auth" || bad.stage == "rbac" {
				clear = []Pod{}
			}
			s.report("blocked", bad.stage, bad.message, 0, clear)
			return
		}
		sshFailure := bad.stage == "ssh"
		if sshFailure {
			s.closeTunnel()
		}
		// A short Watch may end with EOF or an API error. Require sustained
		// availability before resetting its delay. A new tunnel failure after
		// recovery should not inherit the previous API outage's backoff.
		if !s.onlineSince.IsZero() && (sshFailure != retryingSSH || time.Since(s.onlineSince) >= 5*time.Second) {
			backoff = 1
		}
		retryingSSH = sshFailure
		s.report("retrying", bad.stage, bad.message, backoff, nil)
		delay := time.Duration(backoff) * time.Second
		delay = delay*9/10 + time.Duration(rand.Int64N(int64(delay)/10))
		select {
		case <-ctx.Done():
			return
		case <-time.After(delay):
		}
		backoff = min(30, backoff*2)
	}
}

var credentialsRotated = errors.New("credentials rotated")

func watchCredentials(ctx context.Context, cancel context.CancelCauseFunc, files []credentialFile) {
	tick := time.NewTicker(time.Second)
	defer tick.Stop()
	for n := 1; ; n++ {
		select {
		case <-ctx.Done():
			return
		case <-tick.C:
			if credentialsChanged(files, n%60 == 0) {
				cancel(credentialsRotated)
				return
			}
		}
	}
}

func (s *session) attempt(parent context.Context) *problem {
	c, bad := resolve(parent, s.p)
	if bad != nil {
		return bad
	}
	s.credentialScope = c.credentialScope(s.p)
	// Expiry also invalidates a blocked List, a relist in progress and
	// borrowers of the online client. Only the next attempt reads new bytes.
	ctx, cancel := context.WithCancelCause(parent)
	defer cancel(nil)
	if !c.expires.IsZero() {
		timer := time.AfterFunc(time.Until(c.expires), func() { cancel(credentialsRotated) })
		defer timer.Stop()
	}
	if len(c.externalFiles) > 0 {
		go watchCredentials(ctx, cancel, slices.Clone(c.externalFiles))
	}
	bad = s.connect(ctx, c)
	if context.Cause(ctx) == credentialsRotated {
		return nil
	}
	// A server can reject the replaced credential before the first tick.
	if ctx.Err() == nil && bad != nil && (bad.stage == "auth" || bad.stage == "tls" || bad.stage == "rbac") &&
		credentialsChanged(c.externalFiles, true) {
		return nil
	}
	return bad
}

func (s *session) connect(parent context.Context, c *targetConfig) *problem {
	ctx, cancel := context.WithCancel(parent)
	defer cancel()
	s.server = c.url.String()
	s.version = ""
	if s.p.SSH {
		if s.tunnel != nil {
			select {
			case <-s.tunnel.done:
				s.closeTunnel()
			default:
			}
			if s.destination != c.url.Host {
				s.closeTunnel()
			}
		}
		if s.tunnel == nil {
			s.report("ssh", "ssh", "正在验证跳板机身份并建立本地转发。", 0, nil)
			var bad *problem
			s.tunnel, bad = openTunnel(ctx, s.p, c.url)
			if bad != nil {
				return bad
			}
			s.destination = c.url.Host
		}
		go func(t *tunnel) {
			select {
			case <-ctx.Done():
			case <-t.done:
				cancel()
			}
		}(s.tunnel)
	}
	s.report("tls", "tls", "正在验证 API 证书和连接。", 0, nil)
	client, closeIdle, bad := c.client(s.tunnel)
	if bad != nil {
		return bad
	}
	defer closeIdle()
	endpoint := c.base() + "/api/v1"
	if s.p.Namespace != "" {
		endpoint += "/namespaces/" + s.p.Namespace
	}
	k := &kube{http: client, endpoint: endpoint + "/pods", base: c.base(), defaults: c.defaults}
	var version struct{ GitVersion string }
	if b := k.read(ctx, k.base+"/version", 4*time.Second, &version); b == nil {
		s.version = version.GitVersion
	} else if b.stage == "tls" || b.stage == "auth" || ctx.Err() != nil {
		return b
	}
	if ctx.Err() != nil {
		return networkIssue(ctx.Err())
	}
	s.report("syncing", "api", "正在获取 Pod 列表并订阅变更。", 0, nil)
	for n := 0; ; n++ {
		data, rv, bad := k.list(ctx)
		if bad != nil {
			return bad
		}
		bad = s.follow(ctx, k, data, rv)
		if bad != expiredVersion || n >= 2 {
			return bad
		}
		s.report("syncing", "watch", bad.message, 0, nil)
	}
}
func (s *session) follow(parent context.Context, k *kube, data podCache, rv string) *problem {
	ctx, cancel := context.WithCancel(parent)
	defer cancel()
	feed := make(chan change, 64)
	go k.health(ctx, feed)
	begin := func(start string) {
		go func() {
			bad := k.watch(ctx, start, feed)
			sendChange(ctx, feed, change{err: bad})
		}()
	}
	begin(rv)
	publish := func() { s.report("online", "watch", "Pod 列表已同步，正在订阅变更。", 0, data.rows()) }
	var flush, grace <-chan time.Time
	ready := false
	var live *activeClient
	activate := func() {
		grace = nil
		ready = true
		if s.tunnel != nil {
			s.tunnel.log.clear()
		}
		s.onlineSince = time.Now()
		if s.expose != nil {
			// A fresh scope is required even after a 410 and same-client re-list.
			live = &activeClient{profile: s.p, lifetime: ctx, client: k}
			s.expose(live)
		}
		publish()
	}
	defer func() {
		if live != nil {
			// Close borrowing before waiting, but keep the transport and SSH
			// tunnel available for bounded deletion of temporary node shell Pods.
			cancel()
			s.expose(nil)
			if live.nodeShells != nil {
				live.nodeShells.Wait()
			}
		}
	}()
	for {
		select {
		case <-ctx.Done():
			return networkIssue(ctx.Err())
		case <-grace:
			activate()
		case <-flush:
			flush = nil
			publish()
		case c := <-feed:
			if c.err == streamExpired {
				begin(rv)
				continue
			}
			if c.err != nil {
				return c.err
			}
			if c.rv != "" {
				rv = c.rv
			}
			if c.kind == "ready" {
				if !ready {
					// HTTP 200 can be followed by an immediate ERROR or EOF.
					// Do not require traffic to bring a quiet cluster online.
					grace = time.After(100 * time.Millisecond)
				}
				continue
			}
			if !ready {
				activate()
			}
			switch c.kind {
			case "ADDED", "MODIFIED":
				data[c.pod.UID] = c.pod
			case "DELETED":
				delete(data, c.pod.UID)
			case "BOOKMARK":
				continue
			}
			if s.changed != nil && live != nil {
				s.changed(live, c.pod, c.kind == "DELETED")
			}
			if len(data) > 20000 {
				return blocked("api", "当前订阅超过 20,000 个 Pod，请指定命名空间。")
			}
			if flush == nil {
				flush = time.After(85 * time.Millisecond)
			}
		}
	}
}
