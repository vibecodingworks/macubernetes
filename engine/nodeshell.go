package main

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"slices"
	"strconv"
	"sync"
	"time"

	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/types"
	"k8s.io/apimachinery/pkg/util/validation"
	"k8s.io/utils/ptr"
)

const (
	nodeShellImage       = "docker.io/library/busybox:1.37.0@sha256:5b0da975d434fb4475a57a353c505122dffbe8b066b7414a3a4391e20bc41028"
	nodeShellContainer   = "node-shell"
	nodeShellAnnotation  = "macubernetes.dev/node-shell"
	nodeShellMaxSeconds  = 3600
	nodeShellStartTime   = 75 * time.Second
	nodeShellCleanupTime = 3 * time.Second
)

var nodeShellHold = []string{"/bin/sleep", strconv.Itoa(nodeShellMaxSeconds)}

type nodeShellPod struct {
	*kube
	namespace, name, node, key string
	attempted                  bool
	uid                        types.UID
}

func (s *server) runNodeShell(parent context.Context, q streamRequest, send func(streamEvent) bool) *problem {
	live := s.currentClient(q.Profile)
	if live == nil {
		return streamOffline()
	}
	ns := q.Namespace
	if ns == "" {
		ns = q.Profile.Namespace
	}
	if ns == "" {
		ns = live.client.defaults.namespace
	}
	if ns == "" {
		ns = "default"
	}
	if len(validation.IsDNS1123Label(ns)) != 0 || q.Profile.Namespace != "" && q.Profile.Namespace != ns {
		return blocked("config", "节点终端的命名空间无效或超出此连接的范围。")
	}
	if q.Columns == 0 && q.Rows == 0 {
		q.Columns, q.Rows = 80, 24
	}
	if q.Container != "" || q.Shell != "" || !validSize(q.Columns, q.Rows) {
		return blocked("config", "节点终端请求无效。")
	}
	var token [16]byte
	rand.Read(token[:])
	key := hex.EncodeToString(token[:])
	pod := nodeShellPod{kube: live.client, namespace: ns, name: "macubernetes-node-shell-" + key, node: q.Name, key: key}
	ctx, cancel := context.WithCancelCause(parent)
	defer cancel(nil)
	p := &podStream{
		ctx: ctx, cancel: cancel, live: live, terminal: true, nodeShell: true,
		query: readQuery{Profile: q.Profile, Resource: "pods", Namespace: ns, Name: pod.name},
	}
	p.prepareTerminal(q.Columns, q.Rows)
	if bad := s.register(q.StreamID, p); bad != nil {
		return bad
	}
	defer s.unregisterStream(q.StreamID)
	stopLive := context.AfterFunc(live.lifetime, func() { cancel(streamOffline()) })
	defer stopLive()
	var cleanupError *problem
	var once sync.Once
	cleanup := func() {
		once.Do(func() {
			defer live.nodeShells.Done()
			cleanupError = pod.cleanup()
		})
	}
	timer := time.AfterFunc(nodeShellStartTime, func() {
		cancel(blocked("api", "节点终端启动超时，请检查节点状态、镜像拉取和 API 代理。"))
	})
	defer timer.Stop()
	bad := pod.verifyNode(ctx, q.UID)
	if bad == nil {
		bad = pod.create(ctx)
	}
	if bad == nil {
		// Deletion must also run when gRPC Send is stuck and the main stream
		// handler cannot unwind. Creation has finished writing the Pod UID.
		stopCleanup := context.AfterFunc(ctx, cleanup)
		defer stopCleanup()
		s.mu.Lock()
		p.query.UID = string(pod.uid)
		s.mu.Unlock()
		bad = p.attachNodeShell(pod, q.UID, timer, boundedPodSend(p, send))
	}
	if cause, ok := context.Cause(ctx).(*problem); ok {
		bad = cause
	} else if ctx.Err() != nil {
		bad = nil
	}
	// Freeze the outcome before deleting our Pod. Its watch event terminates
	// other attached sessions, but must not turn a normal logout into an error.
	cancel(nil)
	cleanup()
	if cleanupError != nil {
		if bad == nil {
			return cleanupError
		}
		withCleanup := *bad
		withCleanup.message += " " + cleanupError.message
		return &withCleanup
	}
	return bad
}

func (n nodeShellPod) verifyNode(ctx context.Context, uid string) *problem {
	os, bad := n.kube.nodeOS(ctx, n.node, uid)
	if bad != nil {
		return bad
	}
	if os != "linux" {
		return blocked("config", "Kubernetes 节点终端仅支持已确认运行 Linux 的节点。")
	}
	return nil
}

func (n nodeShellPod) collection() string {
	return n.base + "/api/v1/namespaces/" + n.namespace + "/pods"
}

func (n nodeShellPod) manifest() corev1.Pod {
	return corev1.Pod{
		TypeMeta: metav1.TypeMeta{APIVersion: "v1", Kind: "Pod"},
		ObjectMeta: metav1.ObjectMeta{
			Name: n.name, Namespace: n.namespace,
			Labels: map[string]string{
				"app.kubernetes.io/managed-by": "macubernetes",
				"app.kubernetes.io/component":  "node-shell",
			},
			Annotations: map[string]string{nodeShellAnnotation: n.key},
		},
		Spec: corev1.PodSpec{
			NodeName: n.node,
			// Share PID so /proc/1 refers to the node. The fixed exec command
			// joins the other node namespaces only when the terminal opens.
			HostPID:                       true,
			EnableServiceLinks:            ptr.To(false),
			AutomountServiceAccountToken:  ptr.To(false),
			RestartPolicy:                 corev1.RestartPolicyNever,
			ActiveDeadlineSeconds:         ptr.To(int64(nodeShellMaxSeconds)),
			TerminationGracePeriodSeconds: ptr.To(int64(1)),
			Containers: []corev1.Container{{
				Name: nodeShellContainer, Image: nodeShellImage, Command: nodeShellHold,
				Env: []corev1.EnvVar{{Name: "TERM", Value: "xterm-256color"}},
				SecurityContext: &corev1.SecurityContext{
					Privileged: ptr.To(true), RunAsUser: ptr.To(int64(0)), ReadOnlyRootFilesystem: ptr.To(true),
				},
			}},
		},
	}
}

func (n nodeShellPod) owns(pod corev1.Pod) bool {
	return pod.Kind == "Pod" && pod.Name == n.name && pod.Namespace == n.namespace &&
		pod.UID != "" && len(pod.UID) <= 128 && pod.Annotations[nodeShellAnnotation] == n.key
}

func (n nodeShellPod) verifiedSpec(pod corev1.Pod) bool {
	spec := pod.Spec
	if spec.NodeName != n.node || !spec.HostPID || spec.RestartPolicy != corev1.RestartPolicyNever ||
		ptr.Deref(spec.AutomountServiceAccountToken, true) ||
		spec.ActiveDeadlineSeconds == nil || *spec.ActiveDeadlineSeconds < 1 || *spec.ActiveDeadlineSeconds > nodeShellMaxSeconds ||
		len(spec.Containers) != 1 || len(spec.InitContainers) != 0 || len(spec.EphemeralContainers) != 0 {
		return false
	}
	c := spec.Containers[0]
	return c.Name == nodeShellContainer && c.Image == nodeShellImage && slices.Equal(c.Command, nodeShellHold) &&
		len(c.Args) == 0 && c.SecurityContext != nil && ptr.Deref(c.SecurityContext.Privileged, false) &&
		ptr.Deref(c.SecurityContext.RunAsUser, int64(-1)) == 0
}

func (n nodeShellPod) request(ctx context.Context, method, endpoint string, payload any) (*http.Response, *problem) {
	body, err := json.Marshal(payload)
	if err != nil {
		return nil, blocked("config", "节点终端请求无法编码。")
	}
	// The body cannot be replayed and the existing authenticated transport
	// cannot follow redirects across cluster or identity boundaries.
	req, err := http.NewRequestWithContext(ctx, method, endpoint, io.NopCloser(bytes.NewReader(body)))
	if err != nil {
		return nil, blocked("config", "节点终端 API 地址无效。")
	}
	req.ContentLength = int64(len(body))
	req.Header.Set("Accept", "application/json")
	req.Header.Set("Content-Type", "application/json")
	resp, err := n.http.Transport.RoundTrip(req)
	if err != nil {
		return nil, networkIssue(err)
	}
	return resp, nil
}

func (n *nodeShellPod) create(ctx context.Context) *problem {
	if ctx.Err() != nil {
		return streamOffline()
	}
	n.attempted = true
	resp, bad := n.request(ctx, http.MethodPost, n.collection(), n.manifest())
	if bad != nil {
		return bad
	}
	defer resp.Body.Close()
	switch resp.StatusCode {
	case http.StatusCreated:
	case http.StatusForbidden:
		n.attempted = false
		return blocked("rbac", "API 拒绝创建节点调试 Pod（403）。请检查此命名空间的 create pods 权限与特权 Pod 准入策略。")
	case http.StatusNotFound:
		n.attempted = false
		return blocked("config", "节点调试 Pod 的命名空间不存在（404）。")
	case http.StatusBadRequest, http.StatusUnprocessableEntity:
		n.attempted = false
		return blocked("validation", "API 拒绝节点调试 Pod。请检查节点及此命名空间的准入策略。")
	case http.StatusUnauthorized, http.StatusConflict, http.StatusTooManyRequests:
		n.attempted = false
		if resp.StatusCode == http.StatusConflict {
			return blocked("stale", "节点调试 Pod 名称冲突，请重新打开。")
		}
		return statusIssue(resp.StatusCode)
	default:
		return statusIssue(resp.StatusCode)
	}
	var pod corev1.Pod
	if json.NewDecoder(io.LimitReader(resp.Body, maxObjectBytes)).Decode(&pod) != nil || !n.owns(pod) {
		return blocked("api", "API 未返回可核对的节点调试 Pod 身份。")
	}
	n.uid = pod.UID
	if !n.verifiedSpec(pod) {
		return blocked("validation", "服务端修改了节点调试 Pod 的必要配置，会话已停止。")
	}
	return nil
}

func (n nodeShellPod) get(ctx context.Context) (corev1.Pod, *problem) {
	var pod corev1.Pod
	body, bad := n.getAs(ctx, n.collection()+"/"+n.name, "application/json", readStatus("pods"))
	if bad != nil {
		return pod, bad
	}
	defer body.Close()
	if json.NewDecoder(io.LimitReader(body, maxObjectBytes)).Decode(&pod) != nil {
		return corev1.Pod{}, blocked("api", "API 未返回完整的节点调试 Pod。")
	}
	return pod, nil
}

func (n nodeShellPod) waitRunning(ctx context.Context) *problem {
	tick := time.NewTicker(400 * time.Millisecond)
	defer tick.Stop()
	for {
		pod, bad := n.get(ctx)
		if bad != nil {
			return bad
		}
		if !n.owns(pod) || pod.UID != n.uid || pod.DeletionTimestamp != nil {
			return blocked("stale", "节点调试 Pod 已被替换或删除，请重新打开。")
		}
		if !n.verifiedSpec(pod) {
			return blocked("validation", "节点调试 Pod 的配置已变化，会话已停止。")
		}
		if pod.Status.Phase == corev1.PodFailed || pod.Status.Phase == corev1.PodSucceeded {
			return blocked("api", "节点调试 Pod 在启动前已结束，请检查节点与 Pod 事件。")
		}
		for _, c := range pod.Status.ContainerStatuses {
			if c.Name != nodeShellContainer {
				continue
			}
			if pod.Status.Phase == corev1.PodRunning && c.State.Running != nil {
				return nil
			}
			if w := c.State.Waiting; w != nil {
				switch w.Reason {
				case "ErrImagePull", "ImagePullBackOff", "InvalidImageName":
					return blocked("api", "节点无法拉取调试镜像，请检查镜像仓库连通性与拉取策略。")
				case "CreateContainerConfigError", "CreateContainerError", "RunContainerError":
					return blocked("api", "节点无法启动调试容器，请检查容器运行时与 Pod 事件。")
				}
			}
		}
		select {
		case <-ctx.Done():
			return streamOffline()
		case <-tick.C:
		}
	}
}

func (p *podStream) attachNodeShell(pod nodeShellPod, uid string, timer *time.Timer, send func(streamEvent) bool) *problem {
	if bad := pod.waitRunning(p.ctx); bad != nil {
		return bad
	}
	if bad := pod.verifyNode(p.ctx, uid); bad != nil {
		return bad
	}
	// Attach to PID 1's mount, UTS, IPC and network namespaces and its
	// root directory. PID is already shared with the host. A marker from
	// the host shell confirms that namespace switching actually succeeded.
	command := []string{
		"/bin/busybox", "nsenter", "-t", "1", "-m", "-u", "-i", "-n", "-r", "-w", "--",
		"/bin/sh", "-c", "cd / || exit; printf '%s\\n' " + shellReadyMarker + "; exec /bin/sh -i",
	}
	path := pod.collection() + "/" + pod.name
	values := url.Values{
		"command": command, "container": {nodeShellContainer}, "stdin": {"true"}, "stdout": {"true"}, "tty": {"true"},
	}
	conn, bad := p.checkedUpgrade(path, nodeShellContainer, path+"/exec?"+values.Encode(), "exec", "v4.channel.k8s.io")
	if bad != nil {
		return bad
	}
	defer conn.Close()
	if bad = pod.verifyNode(p.ctx, uid); bad != nil {
		return bad
	}
	monitor, stop := context.WithCancel(p.ctx)
	defer stop()
	go func() {
		tick := time.NewTicker(15 * time.Second)
		defer tick.Stop()
		for {
			select {
			case <-monitor.Done():
				return
			case <-tick.C:
			}
			ctx, cancel := context.WithTimeout(monitor, 5*time.Second)
			bad := pod.verifyNode(ctx, uid)
			cancel()
			if bad != nil && monitor.Err() == nil {
				p.cancel(bad)
				return
			}
		}
	}()
	missing, bad := p.shell(conn, "/bin/busybox", true, func() bool {
		if !timer.Stop() || p.ctx.Err() != nil || p.live.lifetime.Err() != nil {
			return false
		}
		p.ready.Store(true)
		return send(streamEvent{State: "ready", Shell: "/bin/sh"})
	}, send)
	if missing || bad != nil && bad.stage == "terminal" && !p.ready.Load() {
		return blocked("terminal", "无法进入节点的 Linux 命名空间或启动 /bin/sh。请检查节点系统与容器运行时。")
	}
	return bad
}

func (n nodeShellPod) cleanup() *problem {
	if !n.attempted {
		return nil
	}
	failed := func() *problem {
		return blocked("cleanup", fmt.Sprintf("无法确认调试 Pod %s/%s 已删除。请检查 delete pods 权限及该 Pod 状态。", n.namespace, n.name))
	}
	ctx, cancel := context.WithTimeout(context.Background(), nodeShellCleanupTime)
	defer cancel()
	if n.uid == "" {
		// The create request may have been committed despite a lost response.
		// Reconcile only the generated name and exact ownership annotation.
		for attempt := 0; ; attempt++ {
			pod, bad := n.get(ctx)
			if bad == nil {
				if !n.owns(pod) {
					return nil
				}
				n.uid = pod.UID
				break
			}
			if bad.stage != "stale" {
				return failed()
			}
			if attempt == 2 {
				return nil
			}
			select {
			case <-ctx.Done():
				return failed()
			case <-time.After(150 * time.Millisecond):
			}
		}
	}
	options := metav1.DeleteOptions{
		TypeMeta:      metav1.TypeMeta{APIVersion: "v1", Kind: "DeleteOptions"},
		Preconditions: &metav1.Preconditions{UID: &n.uid},
	}
	resp, bad := n.request(ctx, http.MethodDelete, n.collection()+"/"+n.name, options)
	if bad != nil {
		return failed()
	}
	resp.Body.Close()
	switch resp.StatusCode {
	case http.StatusOK, http.StatusAccepted, http.StatusNotFound, http.StatusGone:
		return nil
	case http.StatusConflict:
		pod, bad := n.get(ctx)
		if bad == nil && pod.UID != n.uid || bad != nil && bad.stage == "stale" {
			return nil
		}
	}
	return failed()
}
