package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/json"
	"fmt"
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
}

func (p *problem) Error() string               { return p.message }
func blocked(stage, message string) *problem   { return &problem{stage, message, true} }
func transient(stage, message string) *problem { return &problem{stage, message, false} }

const maxManagedBytes = 8 << 20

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
	cfg, err := clientcmd.Load([]byte(p.ConfigText))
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
	file := homeFile(p.File)
	if st, e := os.Stat(file); e != nil || !st.Mode().IsRegular() || st.Size() > maxManagedBytes {
		return nil, blocked("config", "无法读取 kubeconfig，请选择有效的普通文件（最大 8 MiB）。")
	}
	c, e := clientcmd.LoadFromFile(file)
	if e != nil || len(c.Contexts) == 0 || clientcmd.ResolveLocalPaths(c) != nil {
		return nil, blocked("config", "无法解析 kubeconfig，请检查格式和 contexts。")
	}
	return c, nil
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

// Inspection does not contact the network, resolve credentials or run plugins.
func Inspect(p Profile) ([]ClusterInfo, error) {
	c, bad := loadProfile(p)
	if bad != nil {
		return nil, bad
	}
	out := make([]ClusterInfo, 0, len(c.Contexts))
	for name, x := range c.Contexts {
		if x == nil || c.Clusters[x.Cluster] == nil {
			continue
		}
		info := ClusterInfo{Name: name, Namespace: x.Namespace, User: x.AuthInfo}
		if u := serverURL(c.Clusters[x.Cluster].Server); u != nil {
			info.Server = u.String()
		}
		if a := c.AuthInfos[x.AuthInfo]; a != nil && a.Exec != nil {
			info.Exec = a.Exec.Command
			info.ExecDigest = pluginDigest(a.Exec, c.Clusters[x.Cluster])
		}
		out = append(out, info)
	}
	if len(out) == 0 {
		return nil, blocked("config", "找不到有对应集群的 context。")
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].Name == c.CurrentContext || out[j].Name == c.CurrentContext {
			return out[i].Name == c.CurrentContext && i != j
		}
		return out[i].Name < out[j].Name
	})
	return out, nil
}

type targetConfig struct {
	cfg      *rest.Config
	url      *url.URL
	expires  time.Time
	defaults contextDefaults
}

func resolve(ctx context.Context, p Profile) (*targetConfig, *problem) {
	c, bad := loadProfile(p)
	if bad != nil {
		return nil, bad
	}
	name := p.Context
	if name == "" {
		name = c.CurrentContext
	}
	x := c.Contexts[name]
	if x == nil || c.Clusters[x.Cluster] == nil {
		return nil, blocked("config", "当前 context 或关联的集群已不存在，请重新选择。")
	}
	cl := c.Clusters[x.Cluster]
	u := serverURL(cl.Server)
	if u == nil || cl.InsecureSkipTLSVerify {
		return nil, blocked("tls", "需要 HTTPS API 地址和有效的服务器证书校验，请检查 kubeconfig、CA 和 TLS 设置。")
	}
	if p.SSH && cl.ProxyURL != "" {
		return nil, blocked("config", "当前 context 同时配置了 proxy-url 和 SSH，请选择仅使用 SSH 的配置。")
	}
	var digest string
	if a := c.AuthInfos[x.AuthInfo]; a != nil && a.Exec != nil {
		digest = pluginDigest(a.Exec, cl)
	}
	if p.TLSName != "" {
		if !hostValid(p.TLSName) {
			return nil, blocked("tls", "TLS 验证名称应为域名或 IP 地址。")
		}
		cl.TLSServerName = p.TLSName
	}
	if p.Namespace != "" && len(validation.IsDNS1123Label(p.Namespace)) != 0 {
		return nil, blocked("config", "命名空间格式无效。")
	}
	// Never let credential loaders read from arbitrary devices or named
	// pipes. Relative references are already bound to their source directory.
	paths := []string{cl.CertificateAuthority}
	if a := c.AuthInfos[x.AuthInfo]; a != nil {
		paths = append(paths, a.ClientCertificate, a.ClientKey, a.TokenFile)
	}
	for _, path := range paths {
		if path != "" {
			if f, e := os.Stat(path); e != nil || !f.Mode().IsRegular() || f.Size() > 8<<20 {
				return nil, blocked("config", "无法读取引用的 CA、证书、密钥或令牌。请检查文件路径和权限。")
			}
		}
	}
	target := &targetConfig{url: u, defaults: contextDefaults{name: name, namespace: x.Namespace}}
	if a := c.AuthInfos[x.AuthInfo]; a != nil {
		if a.AuthProvider != nil {
			return nil, blocked("auth", "暂不支持旧版 auth-provider，请改用 exec 或证书。")
		}
		if a.Exec != nil {
			if !p.TrustExec || p.ExecDigest == "" || p.ExecDigest != digest {
				return nil, blocked("auth", "外部凭据插件尚未受信任或配置已变化，请重新检查插件后授权。")
			}
			if bad := runCredential(ctx, a, cl, &target.expires); bad != nil {
				return nil, bad
			}
		}
	} else if x.AuthInfo != "" {
		return nil, blocked("auth", "缺少 context 引用的用户。")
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
	if x.InteractiveMode == api.AlwaysExecInteractiveMode || x.Command == "" ||
		(x.APIVersion != "client.authentication.k8s.io/v1" && x.APIVersion != "client.authentication.k8s.io/v1beta1") {
		return blocked("auth", "只支持无需交互的 v1 或 v1beta1 凭据插件，请在终端先登录。")
	}
	spec := map[string]any{"interactive": false}
	if x.ProvideClusterInfo {
		ca := cl.CertificateAuthorityData
		if len(ca) == 0 && cl.CertificateAuthority != "" {
			var err error
			ca, err = os.ReadFile(cl.CertificateAuthority)
			if err != nil {
				return blocked("tls", "无法读取 CA 证书。")
			}
		}
		spec["cluster"] = map[string]any{"server": cl.Server, "tls-server-name": cl.TLSServerName, "certificate-authority-data": ca, "proxy-url": cl.ProxyURL, "config": cl.Extensions["client.authentication.k8s.io/exec"]}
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
