package main

import (
	"bytes"
	"context"
	"errors"
	"io"
	"net"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
)

const sshGuard = "__kh_ssh_guard"

// macOS lacks PR_SET_PDEATHSIG. A dedicated process owns ssh's process group.
// The engine keeps the stdin pipe open only while the forward is wanted. An
// engine crash also closes that pipe; no PID files or global pkill are needed.
func init() {
	if len(os.Args) < 2 || os.Args[1] != sshGuard {
		return
	}
	cmd := exec.Command("/usr/bin/ssh", os.Args[2:]...)
	cmd.Stderr = os.Stderr
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	if cmd.Start() != nil {
		os.Exit(1)
	}
	gone, done := make(chan struct{}), make(chan struct{})
	go func() { io.Copy(io.Discard, os.Stdin); close(gone) }()
	go func() { cmd.Wait(); close(done) }()
	select {
	case <-gone:
		syscall.Kill(-cmd.Process.Pid, syscall.SIGTERM)
		select {
		case <-done:
		case <-time.After(450 * time.Millisecond):
			syscall.Kill(-cmd.Process.Pid, syscall.SIGKILL)
			<-done
		}
	case <-done:
	}
	os.Exit(0)
}

// Keep only a small diagnostic tail, never forward raw ssh/plugin output to UI.
type tail struct {
	mu sync.Mutex
	b  []byte
}

func (t *tail) Write(p []byte) (int, error) {
	t.mu.Lock()
	defer t.mu.Unlock()
	t.b = append(t.b, p...)
	if len(t.b) > 8192 {
		t.b = t.b[len(t.b)-8192:]
	}
	return len(p), nil
}
func (t *tail) clear() { t.mu.Lock(); t.b = nil; t.mu.Unlock() }
func (t *tail) has(phrases ...string) bool {
	t.mu.Lock()
	defer t.mu.Unlock()
	s := strings.ToLower(string(t.b))
	for _, part := range phrases {
		if strings.Contains(s, part) {
			return true
		}
	}
	return false
}

type tunnel struct {
	address string
	pipe    io.WriteCloser
	done    chan struct{}
	log     tail
}

func (t *tunnel) close() {
	_ = t.pipe.Close()
	select {
	case <-t.done:
	case <-time.After(time.Second):
	}
}

func (t *tunnel) diagnose() *problem {
	switch {
	case t.log.has("host key verification failed", "host identification has changed", "host key is known", "host key has changed", "offending"):
		return blocked("ssh", "SSH 主机密钥未知或已变更。请先在终端核验主机指纹并确认 known_hosts。")
	case t.log.has("permission denied", "no supported authentication", "bad permissions", "no such identity", "authentication failed", "load key", "too many authentication", "sign_and_send_pubkey"):
		return blocked("ssh", "SSH 身份认证未通过。请检查账号、密钥或 ssh-agent，仅支持无需交互的登录。")
	case t.log.has("administratively prohibited", "port forwarding is disabled"):
		return blocked("ssh", "跳板机拒绝端口转发，请检查转发权限和目标。")
	case t.log.has("could not resolve hostname"):
		return transient("ssh", "无法解析 SSH 主机，请检查主机名、别名和网络。")
	case t.log.has("bad configuration", "bad owner", "invalid port", "unknown option", "bad local forwarding"):
		return blocked("ssh", "OpenSSH 配置或文件权限无效，请检查本机 SSH 配置。")
	case t.log.has("address already in use"):
		return transient("ssh", "本地转发端口占用，将更换端口。")
	case t.log.has("connect failed", "open failed"):
		return transient("api", "跳板机未能连接转发目标，请检查目标主机、端口和私网 DNS。")
	case t.log.has("connection refused"):
		return transient("ssh", "跳板机拒绝连接，请检查 SSH 地址和端口。")
	default:
		return transient("ssh", "SSH 隧道已断开或跳板机不可达。")
	}
}

func homeFile(path string) string {
	if strings.HasPrefix(path, "~/") {
		if h, err := os.UserHomeDir(); err == nil {
			return filepath.Join(h, path[2:])
		}
	}
	return path
}

var safeName = regexp.MustCompile(`^[A-Za-z0-9_][A-Za-z0-9_.-]*$`)

func hostValid(s string) bool { return safeName.MatchString(s) || net.ParseIP(s) != nil }
func portValid(s string) bool {
	n, e := strconv.ParseUint(s, 10, 16)
	return e == nil && n > 0
}

func sshOptions(p Profile, api *url.URL) ([]string, string, string, *problem) {
	host, user := strings.TrimSpace(p.Host), strings.TrimSpace(p.User)
	if prefix, rest, ok := strings.Cut(host, "@"); ok && user == "" {
		user, host = prefix, rest
	}
	if !hostValid(host) || (user != "" && !safeName.MatchString(user)) || (p.Port != "" && !portValid(p.Port)) {
		return nil, "", "", blocked("ssh", "请填写有效的 SSH Host、用户名和端口。支持已配置的 Host 别名。")
	}
	name, port := api.Hostname(), api.Port()
	if port == "" {
		port = "443"
	}
	if target := strings.TrimSpace(p.Target); target != "" {
		if h, v, e := net.SplitHostPort(target); e == nil {
			name, port = h, v
		} else {
			name = target
		}
	}
	if !hostValid(name) || !portValid(port) {
		return nil, "", "", blocked("ssh", "转发目标应为主机或 host:port，IPv6 地址请使用 [地址]:端口。")
	}
	opts := []string{"-N", "-T", "-a", "-x",
		"-o", "BatchMode=yes",
		"-o", "StrictHostKeyChecking=yes",
		"-o", "UpdateHostKeys=no",
		"-o", "PermitLocalCommand=no",
		"-o", "ExitOnForwardFailure=yes",
		"-o", "ConnectTimeout=9",
		"-o", "ConnectionAttempts=1",
		"-o", "ServerAliveInterval=5",
		"-o", "ServerAliveCountMax=2",
		"-o", "ControlMaster=no",
		"-o", "ControlPath=none",
		"-o", "ControlPersist=no",
		"-o", "ForkAfterAuthentication=no",
		"-o", "Tunnel=no",
		"-o", "ClearAllForwardings=no",
		"-o", "RemoteCommand=none",
	}
	if p.SSHConfig != "" {
		opts = append(opts, "-F", homeFile(p.SSHConfig))
	}
	if p.SSHKnownHosts != "" {
		opts = append(opts, "-o", "UserKnownHostsFile="+strconv.Quote(homeFile(p.SSHKnownHosts)))
	}
	if user != "" {
		opts = append(opts, "-l", user)
	}
	if p.Port != "" {
		opts = append(opts, "-p", p.Port)
	}
	if p.Key != "" {
		path := homeFile(p.Key)
		if f, err := os.Stat(path); err != nil || !f.Mode().IsRegular() {
			return nil, "", "", blocked("ssh", "无法访问所选 SSH 私钥文件。")
		}
		opts = append(opts, "-o", "IdentitiesOnly=yes", "-i", path)
	}
	return opts, host, net.JoinHostPort(name, port), nil
}

func openTunnel(ctx context.Context, p Profile, api *url.URL) (*tunnel, *problem) {
	opts, host, target, bad := sshOptions(p, api)
	if bad != nil {
		return nil, bad
	}
	// Forwardings from the user's ssh_config are additive and cannot be
	// cleared selectively. Refuse extras rather than exposing new listeners.
	checkCtx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	check := exec.CommandContext(checkCtx, "/usr/bin/ssh", append(append([]string{"-G"}, opts...), "--", host)...)
	check.WaitDelay = 500 * time.Millisecond
	check.Env = append(os.Environ(), "LC_ALL=C", "SSH_ASKPASS_REQUIRE=never")
	data, err := check.Output()
	if err != nil {
		return nil, blocked("ssh", "无法解析 SSH 配置，请确认 Host 和配置文件权限。")
	}
	for _, line := range bytes.Split(data, []byte{10}) {
		switch k, _, _ := strings.Cut(string(line), " "); k {
		case "localforward", "remoteforward", "dynamicforward":
			return nil, blocked("ssh", "SSH Host 已包含额外端口转发，请使用不带转发规则的别名。")
		}
	}
	for n := 0; n < 3; n++ {
		t, e := launchForward(ctx, opts, host, target)
		if e == nil {
			return t, nil
		}
		if !t.log.has("address already in use") {
			return nil, e
		}
	}
	return nil, transient("ssh", "没有可用回环端口，稍后重试。")
}

func launchForward(ctx context.Context, opts []string, host, target string) (*tunnel, *problem) {
	t := &tunnel{done: make(chan struct{})}
	addr, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		return t, transient("ssh", "本地端口分配失败。")
	}
	t.address = addr.Addr().String()
	addr.Close()
	self, err := os.Executable()
	if err != nil {
		return t, blocked("ssh", "无法定位隧道监护程序。")
	}
	args := append([]string{sshGuard}, opts...)
	args = append(args, "-L", t.address+":"+target, "--", host)
	cmd := exec.Command(self, args...)
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	cmd.Env = append(os.Environ(), "LC_ALL=C", "SSH_ASKPASS_REQUIRE=never")
	cmd.Stderr = &t.log
	cmd.WaitDelay = 300 * time.Millisecond
	t.pipe, err = cmd.StdinPipe()
	if err != nil || cmd.Start() != nil {
		return t, blocked("ssh", "无法启动 OpenSSH 监护程序。")
	}
	go func() { cmd.Wait(); close(t.done) }()
	timer := time.NewTimer(13 * time.Second)
	tick := time.NewTicker(90 * time.Millisecond)
	defer timer.Stop()
	defer tick.Stop()
	for {
		select {
		case <-ctx.Done():
			t.close()
			return t, transient("ssh", "连接已取消。")
		case <-timer.C:
			t.close()
			return t, transient("ssh", "SSH 建连超时，请检查跳板机和身份认证。")
		case <-t.done:
			return t, t.diagnose()
		case <-tick.C:
			d := net.Dialer{Timeout: 100 * time.Millisecond}
			conn, e := d.DialContext(ctx, "tcp4", t.address)
			if e == nil {
				conn.Close()
				return t, nil
			}
		}
	}
}

// Proxy policy and endpoint are pinned for this session. Keep Host and SNI
// unchanged, including gateway paths. Never fall back to a direct connection.
func (t *tunnel) dial(ctx context.Context, network, unused string) (net.Conn, error) {
	select {
	case <-t.done:
		return nil, errors.New("ssh closed")
	default:
	}
	d := net.Dialer{Timeout: 5 * time.Second}
	return d.DialContext(ctx, "tcp4", t.address)
}
