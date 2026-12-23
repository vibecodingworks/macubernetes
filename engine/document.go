package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"regexp"
	"strconv"
	"strings"

	"k8s.io/apimachinery/pkg/util/validation"
	"sigs.k8s.io/yaml"
)

const (
	maxLogBytes      = 1 << 20
	maxDocumentBytes = 2 << 20
	maxObjectBytes   = 4 << 20
	maxTailLines     = 2000
	redacted         = "[REDACTED]"
)

type textResult struct {
	Text      string `json:"text"`
	Stage     string `json:"stage"`
	Error     string `json:"error"`
	Truncated bool   `json:"truncated"`
}

func (s *server) readText(ctx context.Context, q readQuery, logs bool) textResult {
	result, bad := readOnline(ctx, s, q.Profile, func(ctx context.Context, k *kube) (textResult, *problem) {
		if logs {
			if q.Resource == "" {
				q.Resource = "pods"
			}
			if q.Resource != "pods" {
				return textResult{}, blocked("config", "仅支持读取 Pod 日志。")
			}
			if q.Tail != nil && (*q.Tail < 1 || *q.Tail > maxTailLines) {
				return textResult{}, blocked("config", "日志行数须为 1 到 2,000。")
			}
			if q.Container != "" && len(validation.IsDNS1123Label(q.Container)) != 0 {
				return textResult{}, blocked("config", "容器名称无效。")
			}
		}
		path, ns, bad := q.target(k, true)
		if bad != nil {
			return textResult{}, bad
		}
		q.Namespace = ns
		data, bad := q.fetchObject(ctx, k, path)
		if bad != nil {
			return textResult{}, bad
		}
		if logs {
			return q.logs(ctx, k, path, data)
		}
		return renderDocument(data, q.Resource)
	})
	if bad != nil {
		return textResult{Stage: bad.stage, Error: bad.message}
	}
	return result
}

func readStatus(resource string) func(int) *problem {
	return func(code int) *problem {
		switch code {
		case http.StatusForbidden:
			return blocked("rbac", fmt.Sprintf("当前身份无权读取此资源（403，get %s）。", resource))
		case http.StatusNotFound, http.StatusGone:
			if resource == "pods/log" {
				return blocked("api", "容器日志不可用。")
			}
			return blocked("stale", "对象已不存在，请刷新列表。")
		case http.StatusBadRequest:
			if resource == "pods/log" {
				return blocked("api", "此容器没有可用的日志，请检查容器状态和上次运行记录。")
			}
			return blocked("api", "API 不接受此读取请求。")
		default:
			return statusIssue(code)
		}
	}
}

func (q readQuery) fetchObject(ctx context.Context, k *kube, path string) ([]byte, *problem) {
	body, bad := k.getAs(ctx, path, "application/json", readStatus(q.Resource))
	if bad != nil {
		return nil, bad
	}
	defer body.Close()
	data, err := io.ReadAll(io.LimitReader(body, maxObjectBytes+1))
	if err != nil {
		return nil, networkIssue(err)
	}
	if len(data) > maxObjectBytes {
		return nil, blocked("api", "对象超过 4 MiB，无法安全预览。")
	}
	var obj struct {
		Kind     string
		Metadata objectMeta
	}
	if json.Unmarshal(data, &obj) != nil || obj.Kind != readRoutes[q.Resource].kind {
		return nil, blocked("api", "API 返回的资源类型或格式异常。")
	}
	m := obj.Metadata
	if m.UID != q.UID || m.Name != q.Name || m.Namespace != q.Namespace {
		return nil, blocked("stale", "对象已被替换，请刷新列表并重新选择。")
	}
	return data, nil
}

func (q readQuery) logs(ctx context.Context, k *kube, path string, data []byte) (textResult, *problem) {
	type container struct{ Name string }
	var pod struct {
		Spec struct{ Containers, InitContainers, EphemeralContainers []container }
	}
	if json.Unmarshal(data, &pod) != nil {
		return textResult{}, blocked("api", "无法确认 Pod 中的容器。")
	}
	if q.Container == "" && len(pod.Spec.Containers) == 1 {
		q.Container = pod.Spec.Containers[0].Name
	}
	found := false
	for _, group := range [][]container{pod.Spec.Containers, pod.Spec.InitContainers, pod.Spec.EphemeralContainers} {
		for _, c := range group {
			if c.Name == q.Container && c.Name != "" {
				found = true
			}
		}
	}
	if !found {
		return textResult{}, blocked("config", "请在此 Pod 的容器列表中选择要查看的容器。")
	}
	lines := 200
	if q.Tail != nil {
		lines = *q.Tail
	}
	params := url.Values{
		"container": {q.Container}, "previous": {strconv.FormatBool(q.Previous)},
		"tailLines": {strconv.Itoa(lines)}, "limitBytes": {strconv.Itoa(maxLogBytes)},
		"timestamps": {"true"}, "follow": {"false"},
	}
	body, bad := k.getAs(ctx, path+"/log?"+params.Encode(), "text/plain", readStatus("pods/log"))
	if bad != nil {
		return textResult{}, bad
	}
	raw, err := io.ReadAll(io.LimitReader(body, maxLogBytes+1))
	body.Close()
	if err != nil {
		return textResult{}, networkIssue(err)
	}
	// The Kubernetes log subresource is addressed by name and has no UID
	// precondition. Discard all bytes if our second identity check fails.
	if _, bad = q.fetchObject(ctx, k, path); bad != nil {
		return textResult{}, bad
	}
	truncated := len(raw) >= maxLogBytes
	if len(raw) > maxLogBytes {
		raw = raw[:maxLogBytes]
	}
	// Some proxies ignore tailLines. Apply the same bound locally without
	// allocating one string for each line in a large response.
	start := len(bytes.TrimSuffix(raw, []byte{'\n'}))
	for n := 0; n < lines; n++ {
		start = bytes.LastIndexByte(raw[:start], '\n')
		if start < 0 {
			break
		}
	}
	if start >= 0 {
		raw = raw[start+1:]
		truncated = true
	}
	text := redactText(strings.ToValidUTF8(string(raw), "�"))
	if len(text) > maxLogBytes {
		text = strings.ToValidUTF8(text[:maxLogBytes], "")
		truncated = true
	}
	return textResult{Text: text, Truncated: truncated}, nil
}

// A preview is intentionally not an apply-ready manifest. Remove generated
// ownership and last-applied copies even from nested workload templates.
// Do not follow a reference to a Secret or ConfigMap.
func renderDocument(data []byte, resource string) (textResult, *problem) {
	fail := blocked("api", "无法生成只读 YAML 预览。")
	var obj map[string]any
	d := json.NewDecoder(bytes.NewReader(data))
	d.UseNumber()
	if d.Decode(&obj) != nil || obj == nil {
		return textResult{}, fail
	}
	obj = catalogPreview(resource, obj)
	if !scrubObject(obj, 0) {
		return textResult{}, fail
	}
	clean, err := json.Marshal(obj)
	if err != nil {
		return textResult{}, fail
	}
	out, err := yaml.JSONToYAML(clean)
	if err != nil {
		return textResult{}, fail
	}
	truncated := len(out) > maxDocumentBytes
	if truncated {
		out = out[:maxDocumentBytes]
	}
	return textResult{Text: strings.ToValidUTF8(string(out), ""), Truncated: truncated}, nil
}

var sensitiveKey = regexp.MustCompile(`(?i)(password|passwd|credential|authorization|api[-_.]?key|access[-_.]?key|private[-_.]?key|client[-_.]?key|secret|token|cookie|kubeconfig|dockerconfigjson)$`)
var sensitiveLine = regexp.MustCompile(`(?i)(-----BEGIN .*PRIVATE KEY|-----END .*PRIVATE KEY|\b(bearer|basic)\s+[a-z0-9._+/=-]+|://[^/\s]+:[^/\s]+@|(password|passwd|token|secret|credential|api[-_.]?key|access[-_.]?key|authorization|cookie)["']?\s*[:=]|\beyJ[a-z0-9_-]+\.[a-z0-9_-]+\.)`)

func redactText(value string) string {
	if !sensitiveLine.MatchString(value) {
		return value
	}
	if strings.Contains(strings.ToUpper(value), "PRIVATE KEY-----") {
		return redacted
	}
	lines := strings.Split(value, "\n")
	for i, line := range lines {
		if sensitiveLine.MatchString(line) {
			lines[i] = redacted
		}
	}
	return strings.Join(lines, "\n")
}

func scrubObject(value any, depth int) bool {
	if depth > 96 {
		return false
	}
	switch x := value.(type) {
	case map[string]any:
		for key, v := range x {
			switch strings.ToLower(key) {
			case "managedfields", "kubectl.kubernetes.io/last-applied-configuration":
				delete(x, key)
				continue
			case "annotations", "data", "binarydata", "parameters", "volumeattributes":
				// Never include payloads, even if a map value is nested JSON or a script.
				if annotations, ok := v.(map[string]any); ok {
					delete(annotations, "kubectl.kubernetes.io/last-applied-configuration")
					for k := range annotations {
						annotations[k] = redacted
					}
				} else {
					delete(x, key)
				}
				continue
			case "args", "command", "stringdata", "value", "mountoptions":
				x[key] = redacted
				continue
			}
			if sensitiveKey.MatchString(key) {
				x[key] = redacted
				continue
			}
			if text, ok := v.(string); ok {
				x[key] = redactText(text)
				continue
			}
			if !scrubObject(v, depth+1) {
				return false
			}
		}
	case []any:
		for i, v := range x {
			if text, ok := v.(string); ok {
				x[i] = redactText(text)
				continue
			}
			if !scrubObject(v, depth+1) {
				return false
			}
		}
	}
	return true
}
