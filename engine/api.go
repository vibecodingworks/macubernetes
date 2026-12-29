package main

import (
	"bufio"
	"context"
	"crypto/tls"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"slices"
	"sort"
	"time"
)

// Decode only fields used by the table and inspector. In particular the cache
// must not retain environment variables, volumes or arbitrary Pod metadata.
type podJSON struct {
	Metadata struct {
		UID, Name, Namespace, ResourceVersion string
		CreationTimestamp                     time.Time
		DeletionTimestamp                     *time.Time
		Annotations                           struct {
			DefaultContainer string `json:"kubectl.kubernetes.io/default-container"`
		}
	}
	Spec struct {
		NodeName   string
		Containers []struct{ Name, Image string }
	}
	Status struct {
		Phase, PodIP, Reason  string
		Conditions            []struct{ Type, Status, Reason string }
		ContainerStatuses     []podContainerStatus
		InitContainerStatuses []podContainerStatus
	}
}

type podContainerStatus struct {
	Name         string
	Ready        bool
	RestartCount int
	State        struct {
		Waiting    *struct{ Reason string }
		Running    *struct{}
		Terminated *struct {
			Reason   string
			ExitCode int
		}
	}
}

// Only the current state counts. Never copy a termination message or lastState
// into the snapshot. The bool marks a reason that takes priority over startup.
func (c podContainerStatus) displayState() (string, bool) {
	if w := c.State.Waiting; w != nil {
		switch w.Reason {
		case "":
			return "Waiting", false
		case "Waiting", "PodInitializing", "ContainerCreating":
			return w.Reason, false
		default:
			return w.Reason, true
		}
	}
	if t := c.State.Terminated; t != nil {
		if t.Reason != "" && t.Reason != "Completed" {
			return t.Reason, true
		}
		if t.ExitCode != 0 {
			return "Error", true
		}
		return "Completed", false
	}
	if c.Ready {
		return "Ready", false
	}
	if c.State.Running != nil {
		return "NotReady", false
	}
	return "Unknown", false
}

func (in podJSON) row() Pod {
	m, s := in.Metadata, in.Status
	p := Pod{UID: m.UID, Name: m.Name, Namespace: m.Namespace, Node: in.Spec.NodeName, IP: s.PodIP, Phase: s.Phase, Created: m.CreationTimestamp.Unix(), Containers: []string{}, Images: []string{}}
	ready := 0
	byName := make(map[string]*podContainerStatus, len(s.ContainerStatuses))
	for i := range s.ContainerStatuses {
		c := &s.ContainerStatuses[i]
		if c.Ready {
			ready++
		}
		p.Restarts += c.RestartCount
		byName[c.Name] = c
		if w := c.State.Waiting; w != nil && w.Reason != "" {
			p.Phase = w.Reason
		}
	}
	var reason string
	for _, c := range s.InitContainerStatuses {
		p.Restarts += c.RestartCount
		if state, problem := c.displayState(); problem && reason == "" {
			reason = "Init:" + state
		}
	}
	// The API may return statuses in any order or omit some during startup.
	p.ContainerStates = make([]string, len(in.Spec.Containers))
	for i, c := range in.Spec.Containers {
		p.Containers = append(p.Containers, c.Name)
		p.Images = append(p.Images, c.Image)
		status := byName[c.Name]
		if status == nil {
			p.ContainerStates[i] = "Unknown"
			continue
		}
		state, problem := status.displayState()
		p.ContainerStates[i] = state
		if problem && reason == "" {
			reason = state
		}
	}
	for _, condition := range s.Conditions {
		switch condition.Type {
		case "Ready":
			p.PodReady = new(condition.Status == "True")
		case "PodScheduled":
			// Explain a plain Pending state without exposing scheduler messages.
			if s.Phase == "Pending" && p.Phase == "Pending" && reason == "" && condition.Status == "False" &&
				(condition.Reason == "Unschedulable" || condition.Reason == "SchedulingGated") {
				reason = condition.Reason
			}
		}
	}
	if s.Reason != "" {
		p.Phase = s.Reason
	}
	if m.DeletionTimestamp != nil {
		p.Phase = "Terminating"
	} else if s.Phase == "Running" {
		running := func(name string) bool {
			c := byName[name]
			return c != nil && c.State.Running != nil
		}
		preferred := m.Annotations.DefaultContainer
		if running(preferred) && slices.Contains(p.Containers, preferred) {
			p.ShellContainers = append(p.ShellContainers, preferred)
		}
		for _, name := range p.Containers {
			if running(name) && name != preferred {
				p.ShellContainers = append(p.ShellContainers, name)
			}
		}
	}
	if s.Phase != p.Phase {
		p.RawPhase = s.Phase
	}
	if m.DeletionTimestamp == nil && s.Reason == "" && s.Phase != "Succeeded" && reason != p.Phase {
		p.DisplayReason = reason
	}
	p.Ready = fmt.Sprintf("%d/%d", ready, len(p.Containers))
	return p
}

type podCache map[string]Pod

func (cache podCache) rows() []Pod {
	out := make([]Pod, 0, len(cache))
	for _, p := range cache {
		out = append(out, p)
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].Namespace != out[j].Namespace {
			return out[i].Namespace < out[j].Namespace
		}
		return out[i].Name < out[j].Name
	})
	return out
}

var expiredVersion = transient("watch", "资源版本已过期，正在重新同步。")
var streamExpired = transient("watch", "订阅租期已满。")

func statusIssue(status int) *problem {
	switch status {
	case 401:
		return blocked("auth", "API 拒绝凭据（401），请检查令牌或重新登录。")
	case 403:
		return blocked("rbac", "当前身份缺少 Pod 读取或订阅权限（403）。可尝试指定有权限的命名空间。")
	case 404:
		return blocked("api", "API 路径或命名空间不存在（404），请检查 server 地址。")
	case 410:
		return expiredVersion
	case 429:
		return transient("api", "API 请求限流（429），稍后重试。")
	case 421:
		return blocked("tls", "API 网关未识别目标名称，请检查 Host 与 TLS 名称。")
	}
	if status >= 300 && status < 400 {
		return blocked("api", "API 返回重定向，请配置真实 Kubernetes API 地址。")
	}
	return transient("api", fmt.Sprintf("API 暂时不可用（HTTP %d）。", status))
}
func networkIssue(err error) *problem {
	var cert *tls.CertificateVerificationError
	if errors.As(err, &cert) {
		return blocked("tls", "API 证书验证失败，请检查证书有效期、CA 和 TLS 验证名称。")
	}
	if errors.Is(err, context.DeadlineExceeded) {
		return transient("api", "API 响应超时，正在重新确认连接。")
	}
	return transient("api", "API 连接中断，请检查网络、服务地址和转发目标。")
}

type kube struct {
	http           *http.Client
	endpoint, base string
	defaults       contextDefaults
}

func (k *kube) get(ctx context.Context, endpoint string) (io.ReadCloser, *problem) {
	return k.getAs(ctx, endpoint, "application/json", statusIssue)
}
func (k *kube) getAs(ctx context.Context, endpoint, accept string, issue func(int) *problem) (io.ReadCloser, *problem) {
	req, err := http.NewRequestWithContext(ctx, "GET", endpoint, nil)
	if err != nil {
		return nil, blocked("config", "API 地址无效。")
	}
	req.Header.Set("Accept", accept)
	rsp, err := k.http.Do(req)
	if err != nil {
		return nil, networkIssue(err)
	}
	if rsp.StatusCode != http.StatusOK {
		rsp.Body.Close()
		return nil, issue(rsp.StatusCode)
	}
	return rsp.Body, nil
}
func (k *kube) read(ctx context.Context, endpoint string, d time.Duration, dst any) *problem {
	ctx, cancel := context.WithTimeout(ctx, d)
	defer cancel()
	body, bad := k.get(ctx, endpoint)
	if bad != nil {
		return bad
	}
	defer body.Close()
	if err := json.NewDecoder(io.LimitReader(body, 48<<20)).Decode(dst); err != nil {
		if ctx.Err() != nil {
			return networkIssue(ctx.Err())
		}
		return transient("api", "API 数据未完整返回或格式异常。")
	}
	return nil
}
func (k *kube) list(ctx context.Context) (podCache, string, *problem) {
	data := make(podCache)
	names := make(map[[2]string]bool)
	tokens := make(map[string]bool)
	var version string
	query := url.Values{"limit": {"300"}}
	for n := 0; n < 100; n++ {
		var result struct {
			Kind     string
			Metadata struct{ Continue, ResourceVersion string }
			Items    []podJSON
		}
		if bad := k.read(ctx, k.endpoint+"?"+query.Encode(), 9*time.Second, &result); bad != nil {
			return nil, "", bad
		}
		if result.Kind != "PodList" || result.Metadata.ResourceVersion == "" || result.Items == nil {
			return nil, "", blocked("api", "服务响应不是有效的 Kubernetes PodList。")
		}
		// A watch resumed from a newer page's version would miss changes
		// (including deletions) to objects already read on earlier pages.
		if n > 0 && result.Metadata.ResourceVersion != version {
			return nil, "", transient("api", "Pod 分页版本不一致，正在重新同步。")
		}
		version = result.Metadata.ResourceVersion
		for _, r := range result.Items {
			p := r.row()
			name := [2]string{p.Namespace, p.Name}
			if _, duplicate := data[p.UID]; duplicate || names[name] || p.UID == "" || p.Namespace == "" || p.Name == "" {
				return nil, "", transient("api", "Pod 列表中的对象标识缺失或重复，正在重新同步。")
			}
			names[name] = true
			data[p.UID] = p
		}
		if len(data) > 20000 {
			return nil, "", blocked("api", "当前列表超过 20,000 个 Pod，请缩小到单个命名空间。")
		}
		if result.Metadata.Continue == "" {
			return data, version, nil
		}
		if tokens[result.Metadata.Continue] {
			return nil, "", transient("api", "Pod 分页标记重复，正在重新同步。")
		}
		tokens[result.Metadata.Continue] = true
		query.Set("continue", result.Metadata.Continue)
	}
	return nil, "", blocked("api", "分页过多，请指定命名空间后重试。")
}

type change struct {
	kind, rv string
	pod      Pod
	err      *problem
}

func sendChange(ctx context.Context, ch chan<- change, c change) bool {
	select {
	case ch <- c:
		return true
	case <-ctx.Done():
		return false
	}
}
func (k *kube) watch(parent context.Context, rv string, out chan<- change) *problem {
	ctx, cancel := context.WithTimeout(parent, 65*time.Second)
	defer cancel()
	q := url.Values{"watch": {"true"}, "timeoutSeconds": {"60"}, "resourceVersion": {rv}, "allowWatchBookmarks": {"true"}}
	body, bad := k.get(ctx, k.endpoint+"?"+q.Encode())
	if bad != nil {
		return bad
	}
	defer body.Close()
	sendChange(ctx, out, change{kind: "ready"})
	t := time.Now()
	scan := bufio.NewScanner(body)
	scan.Buffer(make([]byte, 64<<10), 16<<20)
	for scan.Scan() {
		if len(scan.Bytes()) == 0 {
			continue
		}
		var obj struct {
			Type   string
			Object json.RawMessage
		}
		if json.Unmarshal(scan.Bytes(), &obj) != nil {
			return transient("watch", "收到无效的 Watch 响应。")
		}
		if obj.Type == "ERROR" {
			var status struct{ Code int }
			json.Unmarshal(obj.Object, &status)
			return statusIssue(status.Code)
		}
		var raw podJSON
		if json.Unmarshal(obj.Object, &raw) != nil {
			return transient("watch", "Pod 变更解析失败。")
		}
		// Never advance the resume cursor or activate a new subscription for
		// an incomplete change. A bookmark carries only a resourceVersion.
		m := raw.Metadata
		valid := m.ResourceVersion != ""
		switch obj.Type {
		case "ADDED", "MODIFIED":
			valid = valid && m.UID != "" && m.Name != "" && m.Namespace != ""
		case "DELETED":
			valid = valid && m.UID != ""
		case "BOOKMARK":
		default:
			return transient("watch", "订阅事件类型无效。")
		}
		if !valid {
			return transient("watch", "Pod 变更缺少对象标识或版本，正在重新同步。")
		}
		if !sendChange(ctx, out, change{kind: obj.Type, pod: raw.row(), rv: raw.Metadata.ResourceVersion}) {
			break
		}
	}
	// A broken response near the lease boundary still invalidates the
	// subscription. Only normal EOF or our own lease deadline can renew it.
	if time.Since(t) >= 50*time.Second && (scan.Err() == nil || ctx.Err() == context.DeadlineExceeded) {
		return streamExpired
	}
	return transient("watch", "Watch 提前结束，正在恢复资源订阅。")
}

func (k *kube) health(ctx context.Context, out chan<- change) {
	timer := time.NewTicker(5 * time.Second)
	defer timer.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-timer.C:
			var response struct{ Kind string }
			bad := k.read(ctx, k.endpoint+"?limit=1", 3*time.Second, &response)
			if bad == nil && response.Kind != "PodList" {
				bad = transient("api", "API 探测响应异常。")
			}
			if bad != nil {
				sendChange(ctx, out, change{err: bad})
				return
			}
		}
	}
}
