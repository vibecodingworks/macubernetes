package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"
	"syscall"
	"time"

	"k8s.io/apimachinery/pkg/util/validation"
	"k8s.io/client-go/rest"
	"k8s.io/client-go/tools/clientcmd"
	api "k8s.io/client-go/tools/clientcmd/api"
)

type problem struct {
	stage, message string
	fatal          bool
	readDenied     bool // GET of the object itself, not just its log/exec/portforward subresource
}

func (p *problem) Error() string { return p.message }
func blocked(stage, message string) *problem {
	return &problem{stage: stage, message: message, fatal: true}
}
func transient(stage, message string) *problem { return &problem{stage: stage, message: message} }

const maxManagedBytes = 8 << 20

// Foundation commonly emits escaped slashes in JSON. client-go first feeds
// the bytes to a YAML decoder which rejects that legal JSON escape. Remove
// only those escapes, preserving literal backslashes, key order and numbers.
func kubeconfigBytes(data []byte) []byte {
	if !bytes.Contains(data, []byte{'\\', '/'}) || !json.Valid(data) {
		return data
	}
	out := make([]byte, 0, len(data))
	for i := 0; i < len(data); i++ {
		if data[i] == '\\' {
			i++ // json.Valid guarantees an escape partner
			if data[i] != '/' {
				out = append(out, '\\')
			}
		}
		out = append(out, data[i])
	}
	return out
}

// No file is created or loaded for a managed source. API and exec references
// use the source's directory, never the process working directory or ~/.kube.
func managedConfig(p Profile) (*api.Config, *problem) {
	if len(p.ConfigText) > maxManagedBytes {
		return nil, blocked("config", "kubeconfig 不能超过 8 MiB。")
	}
	if strings.TrimSpace(p.ConfigText) == "" {
		return nil, blocked("config", "未能读取kubeconfig 内容，请重新导入。")
	}
	if p.BaseDir != "" && (!filepath.IsAbs(p.BaseDir) || strings.ContainsRune(p.BaseDir, 0)) {
		return nil, blocked("config", "配置文件的目录必须是绝对路径。")
	}
	cfg, err := clientcmd.Load(kubeconfigBytes([]byte(p.ConfigText)))
	if err != nil || len(cfg.Contexts) == 0 {
		return nil, blocked("config", "无法解析kubeconfig，请检查格式和 contexts。")
	}
	refs := clientcmd.GetConfigFileReferences(cfg)
	if p.BaseDir == "" {
		for _, ref := range refs {
			if *ref != "" && !filepath.IsAbs(*ref) {
				return nil, blocked("config", "粘贴的 kubeconfig 含相对路径，请改用绝对路径、内嵌证书，或从原文件导入。")
			}
		}
	} else if err := clientcmd.ResolvePaths(refs, p.BaseDir); err != nil {
		return nil, blocked("config", "无法解析kubeconfig 中的文件路径。")
	}
	return cfg, nil
}

func loadProfile(p Profile) (*api.Config, *problem) {
	if strings.HasPrefix(p.File, "managed://") {
		return managedConfig(p)
	}
	file, err := filepath.Abs(homeFile(p.File))
	if err != nil {
		return nil, blocked("config", "无法读取 kubeconfig，请选择有效的普通文件（最大 8 MiB）。")
	}
	data, _ := readCredential(file)
	if data == nil {
		return nil, blocked("config", "无法读取 kubeconfig，请选择有效的普通文件（最大 8 MiB）。")
	}
	return managedConfig(Profile{BaseDir: filepath.Dir(file), ConfigText: string(data)})
}
func serverURL(s string) *url.URL {
	u, e := url.Parse(s)
	if e != nil || !hostValid(u.Hostname()) || u.Scheme != "https" || u.User != nil || u.Fragment != "" || u.RawQuery != "" || (u.Port() != "" && !portValid(u.Port())) {
		return nil
	}
	return u
}

// Bind consent to the plugin invocation AND the cluster to which its
// credentials would be sent. Never persist the arguments or their environment.
func pluginDigest(x *api.ExecConfig, cluster *api.Cluster) string {
	b, err := json.Marshal([]any{x, cluster})
	if err != nil {
		return ""
	}
	return fmt.Sprintf("%x", sha256.Sum256(b))
}

// Share the deterministic checks with resolve. client-go's Validate and
// ConfirmUsable also open referenced files, so do not call them during import.
func contextProblem(x *api.Context, cl *api.Cluster, a *api.AuthInfo, u *url.URL) *problem {
	// client-go accepts empty map keys and can match them to omitted references.
	// An unspecified user is anonymous only if no such account was resolved.
	switch {
	case strings.TrimSpace(x.Cluster) == "":
		return blocked("config", "此 Context 缺少有效的集群名称，请明确指定集群。")
	case cl == nil:
		return blocked("config", "找不到此 Context 引用的集群。")
	case u == nil:
		return blocked("tls", "API Server 需要有效的 HTTPS 地址。")
	case cl.InsecureSkipTLSVerify:
		return blocked("tls", "请关闭 insecure-skip-tls-verify 并配置可信的 CA。")
	case cl.CertificateAuthority != "" && len(cl.CertificateAuthorityData) > 0:
		return blocked("tls", "CA 文件和内嵌 CA 证书只能使用一种。")
	case a != nil && strings.TrimSpace(x.AuthInfo) == "":
		return blocked("auth", "此 Context 匹配到空名称用户，请明确指定用户或移除空名称账户。")
	case a == nil && x.AuthInfo != "":
		return blocked("auth", "找不到此 Context 引用的用户。")
	case a != nil && a.AuthProvider != nil:
		return blocked("auth", "暂不支持旧版 auth-provider，请改用 exec 或证书。")
	}
	if cl.ProxyURL != "" {
		u, err := url.Parse(cl.ProxyURL)
		if err != nil || u.Hostname() == "" || (u.Scheme != "http" && u.Scheme != "https" && u.Scheme != "socks5") {
			return blocked("config", "proxy-url 需要有效的 HTTP、HTTPS 或 SOCKS5 地址。")
		}
	}
	if a == nil {
		return nil // No user was specified. Anonymous access is valid.
	}
	if e := a.Exec; e != nil {
		if e.InteractiveMode == api.AlwaysExecInteractiveMode || e.Command == "" ||
			(e.APIVersion != "client.authentication.k8s.io/v1" && e.APIVersion != "client.authentication.k8s.io/v1beta1") {
			return blocked("auth", "只支持无需交互的 v1 或 v1beta1 凭据插件。")
		}
		return nil // The plugin supplies its own credentials.
	}
	if (a.Token != "" || a.TokenFile != "") && (a.Username != "" || a.Password != "") {
		return blocked("auth", "令牌和用户名密码只能使用一种。")
	}
	if (a.ClientCertificate != "" && len(a.ClientCertificateData) > 0) || (a.ClientKey != "" && len(a.ClientKeyData) > 0) {
		return blocked("tls", "客户端证书和私钥请分别选择文件或内嵌内容。")
	}
	if (a.ClientCertificate != "" || len(a.ClientCertificateData) > 0) && a.ClientKey == "" && len(a.ClientKeyData) == 0 {
		return blocked("tls", "客户端证书缺少对应的私钥。")
	}
	return nil
}

func profileProblem(p Profile, cl *api.Cluster, u *url.URL) *problem {
	if p.SSH && cl.ProxyURL != "" {
		return blocked("config", "SSH 与 proxy-url 不能同时使用。")
	}
	if p.TLSName != "" && !hostValid(p.TLSName) {
		return blocked("tls", "TLS 验证名称应为域名或 IP 地址。")
	}
	if p.Namespace != "" && len(validation.IsDNS1123Label(p.Namespace)) != 0 {
		return blocked("config", "命名空间格式无效。")
	}
	if p.SSH {
		// Validate SSH syntax without probing the file or invoking OpenSSH.
		p.Key = ""
		_, _, _, bad := sshOptions(p, u)
		return bad
	}
	return nil
}

// Parse inline credentials only for the selected context. Several contexts
// may share the same large certificate chain. Never return raw parser errors.
func inlineTLSIssue(cl *api.Cluster, a *api.AuthInfo) string {
	if len(cl.CertificateAuthorityData) > 0 && !x509.NewCertPool().AppendCertsFromPEM(cl.CertificateAuthorityData) {
		return "无法解析内嵌 CA 证书。"
	}
	if a != nil && a.Exec == nil && len(a.ClientCertificateData) > 0 && len(a.ClientKeyData) > 0 {
		if _, err := tls.X509KeyPair(a.ClientCertificateData, a.ClientKeyData); err != nil {
			return "内嵌客户端证书与私钥无效或不匹配。"
		}
	}
	return ""
}

// Inspection does not contact the network, resolve credentials or run plugins.
func Inspect(p Profile) ([]ClusterInfo, error) {
	c, bad := loadProfile(p)
	if bad != nil {
		return nil, bad
	}
	out := make([]ClusterInfo, 0, len(c.Contexts))
	for name, x := range c.Contexts {
		if strings.TrimSpace(name) == "" || x == nil {
			continue
		}
		info := ClusterInfo{Name: name, Namespace: x.Namespace, User: x.AuthInfo}
		cl, a := c.Clusters[x.Cluster], c.AuthInfos[x.AuthInfo]
		var u *url.URL
		if cl != nil {
			info.HasProxy = cl.ProxyURL != ""
			if u = serverURL(cl.Server); u != nil {
				info.Server = u.String()
			}
		}
		if bad := contextProblem(x, cl, a, u); bad != nil {
			info.Issue = bad.message
		} else if name == p.Context {
			if bad := profileProblem(p, cl, u); bad != nil {
				info.OptionsIssue = bad.message
			} else {
				info.Issue = inlineTLSIssue(cl, a)
			}
		}
		if info.Issue == "" && a != nil && a.Exec != nil {
			info.Exec = a.Exec.Command
			info.ExecDigest = pluginDigest(a.Exec, cl)
		}
		out = append(out, info)
	}
	if len(out) == 0 {
		return nil, blocked("config", "找不到名称有效的 Context。")
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].Name == c.CurrentContext || out[j].Name == c.CurrentContext {
			return out[i].Name == c.CurrentContext && i != j
		}
		return out[i].Name < out[j].Name
	})
	// Do not silently retarget a broken current-context to the first sorted entry.
	out[0].NeedsSelection = out[0].Name != c.CurrentContext && (c.CurrentContext != "" || c.Contexts[""] != nil)
	return out, nil
}

type targetConfig struct {
	cfg           *rest.Config
	url           *url.URL
	expires       time.Time
	defaults      contextDefaults
	externalFiles []credentialFile
}

type credentialFile struct {
	path   string
	info   os.FileInfo
	digest [sha256.Size]byte
}

// Projected credentials may be symlinks. Check the actual open descriptor
// without waiting for a FIFO writer, and bound reads even if the file grows.
func readCredential(path string) ([]byte, os.FileInfo) {
	before, err := os.Stat(path)
	if err != nil || !before.Mode().IsRegular() || before.Size() <= 0 || before.Size() > maxManagedBytes {
		return nil, nil
	}
	f, err := os.OpenFile(path, os.O_RDONLY|syscall.O_NONBLOCK, 0)
	if err != nil {
		return nil, nil
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil || !os.SameFile(before, info) || !info.Mode().IsRegular() || info.Size() != before.Size() {
		return nil, nil
	}
	data, err := io.ReadAll(io.LimitReader(f, info.Size()+1))
	if err != nil || int64(len(data)) != info.Size() {
		return nil, nil
	}
	return data, info
}

// Do this before clientcmd validation, which can reopen paths itself.
// In particular, client-go refreshes token and TLS files independently.
// A dry-run and its confirmation must never span two identities.
func (c *targetConfig) pinFiles(cl *api.Cluster, a *api.AuthInfo) *problem {
	pin := func(path *string, dst *[]byte) bool {
		if *path == "" {
			return true
		}
		data, info := readCredential(*path)
		if data == nil {
			return false
		}
		c.externalFiles = append(c.externalFiles, credentialFile{*path, info, sha256.Sum256(data)})
		*path, *dst = "", data
		return true
	}
	if !pin(&cl.CertificateAuthority, &cl.CertificateAuthorityData) {
		return blocked("tls", "无法读取引用的 CA 证书，请检查文件路径和权限。")
	}
	if a == nil || a.Exec != nil {
		return nil // runCredential replaces any static certificate and token.
	}
	if !pin(&a.ClientCertificate, &a.ClientCertificateData) || !pin(&a.ClientKey, &a.ClientKeyData) {
		return blocked("auth", "无法读取引用的客户端证书或私钥，请检查文件路径和权限。")
	}
	if a.TokenFile != "" {
		var token []byte
		if !pin(&a.TokenFile, &token) || len(bytes.TrimSpace(token)) == 0 {
			return blocked("auth", "无法读取引用的令牌，请检查文件内容和权限。")
		}
		// Prefer a successfully loaded tokenFile over the inline fallback.
		a.Token = string(bytes.TrimSpace(token))
	}
	return nil
}

// Metadata checks keep steady-state I/O small. Periodically check the
// contents as well, including same-size replacements with preserved mtimes.
func credentialsChanged(files []credentialFile, verify bool) bool {
	for i, file := range files {
		if !verify {
			info, err := os.Stat(file.path)
			if err == nil && os.SameFile(file.info, info) && file.info.Size() == info.Size() &&
				file.info.Mode() == info.Mode() && file.info.ModTime().Equal(info.ModTime()) {
				continue
			}
		}
		data, info := readCredential(file.path)
		if data == nil || sha256.Sum256(data) != file.digest {
			return true
		}
		files[i].info = info // A rewrite with unchanged contents need not interrupt a terminal.
	}
	return false
}

func resolve(ctx context.Context, p Profile) (*targetConfig, *problem) {
	c, bad := loadProfile(p)
	if bad != nil {
		return nil, bad
	}
	name := p.Context
	// A saved instance always targets an explicit context. Only anonymous
	// callers with no ambiguous empty map key can use the source default.
	if name == "" && p.ID == "" && c.Contexts[""] == nil {
		name = c.CurrentContext
	}
	x := c.Contexts[name]
	if strings.TrimSpace(name) == "" || x == nil || c.Clusters[x.Cluster] == nil {
		return nil, blocked("config", "当前 context 或关联的集群已不存在，请重新选择。")
	}
	cl := c.Clusters[x.Cluster]
	u := serverURL(cl.Server)
	if bad := contextProblem(x, cl, c.AuthInfos[x.AuthInfo], u); bad != nil {
		return nil, bad
	}
	if bad := profileProblem(p, cl, u); bad != nil {
		return nil, bad
	}
	a := c.AuthInfos[x.AuthInfo]
	// Match the exact invocation and original cluster as shown by Inspect,
	// before materializing referenced files or applying a TLS override.
	if a != nil && a.Exec != nil && (!p.TrustExec || p.ExecDigest == "" || p.ExecDigest != pluginDigest(a.Exec, cl)) {
		return nil, blocked("auth", "外部凭据插件尚未受信任或配置已变化，请重新检查插件后授权。")
	}
	if p.TLSName != "" {
		cl.TLSServerName = p.TLSName
	}
	target := &targetConfig{url: u, defaults: contextDefaults{name: name, namespace: x.Namespace}}
	if bad := target.pinFiles(cl, a); bad != nil {
		return nil, bad
	}
	if a != nil && a.Exec != nil {
		if bad := runCredential(ctx, a, cl, &target.expires); bad != nil {
			return nil, bad
		}
	}
	rc, err := clientcmd.NewNonInteractiveClientConfig(*c, name, &clientcmd.ConfigOverrides{}, nil).ClientConfig()
	if err != nil {
		return nil, blocked("config", "无法载入 context，请检查用户、证书和文件路径。")
	}
	rc.UserAgent = "Macubernetes/0.1.0"
	target.cfg = rc
	return target, nil
}

type pluginOutput struct{ buf bytes.Buffer }

func (o *pluginOutput) Write(b []byte) (int, error) {
	if o.buf.Len()+len(b) > 1<<20 {
		return 0, fmt.Errorf("credential response too large")
	}
	return o.buf.Write(b)
}

// client-go's default exec authenticator may wait indefinitely on an external
// process. Run it once per connection under this session's deadline instead.
func runCredential(parent context.Context, a *api.AuthInfo, cl *api.Cluster, expires *time.Time) *problem {
	x := a.Exec
	spec := map[string]any{"interactive": false}
	if x.ProvideClusterInfo {
		spec["cluster"] = map[string]any{"server": cl.Server, "tls-server-name": cl.TLSServerName, "certificate-authority-data": cl.CertificateAuthorityData, "proxy-url": cl.ProxyURL, "config": cl.Extensions["client.authentication.k8s.io/exec"]}
	}
	input, _ := json.Marshal(map[string]any{"apiVersion": x.APIVersion, "kind": "ExecCredential", "spec": spec})
	ctx, cancel := context.WithTimeout(parent, 10*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, x.Command, x.Args...)
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	cmd.Cancel = func() error { return syscall.Kill(-cmd.Process.Pid, syscall.SIGKILL) }
	cmd.WaitDelay = time.Second
	cmd.Env = os.Environ()
	for _, e := range x.Env {
		cmd.Env = append(cmd.Env, e.Name+"="+e.Value)
	}
	cmd.Env = append(cmd.Env, "KUBERNETES_EXEC_INFO="+string(input))
	var out pluginOutput
	cmd.Stdout = &out
	var reply struct {
		APIVersion, Kind string
		Status           struct {
			Token, ClientCertificateData, ClientKeyData string
			ExpirationTimestamp                         time.Time
		}
	}
	if cmd.Run() != nil || json.Unmarshal(out.buf.Bytes(), &reply) != nil || reply.APIVersion != x.APIVersion || reply.Kind != "ExecCredential" {
		return blocked("auth", "凭据插件执行失败或超时，请确认程序路径、有效登录和非交互模式。")
	}
	s := reply.Status
	if (s.Token == "" && s.ClientCertificateData == "") || ((s.ClientCertificateData == "") != (s.ClientKeyData == "")) || (!s.ExpirationTimestamp.IsZero() && s.ExpirationTimestamp.Before(time.Now().Add(time.Second))) {
		return blocked("auth", "插件未返回有效的凭据。")
	}
	a.Exec = nil
	a.Token, a.TokenFile = s.Token, ""
	a.ClientCertificate, a.ClientKey = "", ""
	a.ClientCertificateData, a.ClientKeyData = []byte(s.ClientCertificateData), []byte(s.ClientKeyData)
	*expires = s.ExpirationTimestamp
	return nil
}

func (c *targetConfig) client(t *tunnel) (*http.Client, func(), *problem) {
	rc := c.cfg
	tlsCfg, err := rest.TLSConfigFor(rc)
	if err != nil {
		return nil, nil, blocked("tls", "无法加载 CA、客户端证书或密钥。")
	}
	dialer := &net.Dialer{Timeout: 5 * time.Second, KeepAlive: 15 * time.Second}
	tr := &http.Transport{TLSClientConfig: tlsCfg, Proxy: rc.Proxy, DialContext: dialer.DialContext, ForceAttemptHTTP2: true,
		ResponseHeaderTimeout: 8 * time.Second, TLSHandshakeTimeout: 5 * time.Second, IdleConnTimeout: 30 * time.Second, MaxIdleConnsPerHost: 3}
	if t != nil {
		tr.Proxy = nil
		tr.DialContext = t.dial
	} else if tr.Proxy == nil {
		tr.Proxy = http.ProxyFromEnvironment
	}
	// SPDY uses an HTTP/1.1 upgrade. Share the exact dialer, TLS settings,
	// proxy and authentication stack of the online client, never its HTTP/2 pool.
	upgrade := tr.Clone()
	upgrade.Protocols = new(http.Protocols)
	upgrade.Protocols.SetHTTP1(true)
	upgrade.ForceAttemptHTTP2 = false
	upgrade.TLSNextProto = nil
	if upgrade.TLSClientConfig != nil {
		upgrade.TLSClientConfig.NextProtos = []string{"http/1.1"}
	}
	wrap, err := rest.HTTPWrappersForConfig(rc, apiTransport{tr, upgrade})
	if err != nil {
		return nil, nil, blocked("auth", "无法配置 API 请求凭据。")
	}
	client := &http.Client{Transport: wrap, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	return client, func() { tr.CloseIdleConnections(); upgrade.CloseIdleConnections() }, nil
}
func (c *targetConfig) base() string { return strings.TrimRight(c.url.String(), "/") }
