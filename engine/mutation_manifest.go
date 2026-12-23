package main

import (
	"bytes"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"maps"
	"reflect"
	"strconv"
	"strings"
	"time"

	"sigs.k8s.io/yaml"
)

const restartAnnotation = "kubectl.kubernetes.io/restartedAt"
const maxReplicas = 10000

var protectionKeys = [...]string{"macubernetes.io/protect", "macubernetes.io/protect-delete", "macubernetes.io/deletion-protection"}

type workload map[string]any
type workloadTarget struct {
	mutationRequest
	live *activeClient
	path string
}

func decodeWorkload(raw []byte) workload {
	var obj workload
	d := json.NewDecoder(bytes.NewReader(raw))
	d.UseNumber()
	if !json.Valid(raw) || d.Decode(&obj) != nil {
		return nil
	}
	return obj
}
func fields(v any) map[string]any         { m, _ := v.(map[string]any); return m }
func (obj workload) meta() map[string]any { return fields(obj["metadata"]) }
func (obj workload) spec() map[string]any { return fields(obj["spec"]) }
func (obj workload) version() string      { s, _ := obj.meta()["resourceVersion"].(string); return s }
func (obj workload) restartTime() string {
	pod := fields(obj.spec()["template"])
	meta := fields(pod["metadata"])
	stamp, _ := fields(meta["annotations"])[restartAnnotation].(string)
	if _, err := time.Parse(time.RFC3339Nano, stamp); err != nil {
		return ""
	}
	return stamp
}
func (w workloadTarget) matches(obj workload) bool {
	m := obj.meta()
	return obj["apiVersion"] == w.apiVersion() && obj["kind"] == readRoutes[w.Resource].kind &&
		m["uid"] == w.UID && m["namespace"] == w.Namespace && m["name"] == w.Name &&
		obj.version() != "" && len(obj.version()) <= 256 && (obj.spec() != nil || w.Resource == "configmaps")
}

func (w workloadTarget) allowed(obj workload) *problem {
	if obj.meta()["deletionTimestamp"] != nil {
		return blocked("stale", "对象正在删除，不能再修改。")
	}
	if w.Action == "delete" {
		if strings.HasPrefix(w.Namespace, "kube-") {
			return blocked("protected", "不允许删除 Kubernetes 系统命名空间中的工作负载。")
		}
		for _, source := range []string{"labels", "annotations"} {
			m := fields(obj.meta()[source])
			for _, key := range protectionKeys {
				if val, ok := m[key]; ok && val != "false" {
					return blocked("protected", "此工作负载已启用删除保护。")
				}
			}
		}
	}
	if w.Action == "restart" && (obj.spec()["paused"] == true || fields(obj.spec()["updateStrategy"])["type"] == "OnDelete") {
		return blocked("config", "此工作负载已暂停或使用 OnDelete 策略，无法自动滚动重启。")
	}
	return nil
}

// Project only editable fields. Server metadata, status, owner references,
// annotations and finalizers are not part of an Apply request. In particular,
// never convert the read-only redacted YAML preview into a write payload.
func (w workloadTarget) projection(obj workload) workload {
	m := obj.meta()
	meta := map[string]any{"namespace": w.Namespace, "name": w.Name, "uid": w.UID, "resourceVersion": obj.version()}
	value := workload{"apiVersion": w.apiVersion(), "kind": readRoutes[w.Resource].kind, "metadata": meta}
	if w.mergeEdit() {
		w.projectMerge(obj, value)
		return value
	}
	switch w.Action {
	case "apply":
		if labels, ok := m["labels"]; ok {
			meta["labels"] = labels
		}
		value["spec"] = obj.spec()
	case "scale":
		value["spec"] = map[string]any{"replicas": obj.spec()["replicas"]}
	case "restart":
		if stamp := obj.restartTime(); stamp != "" {
			value["spec"] = restartSpec(stamp)
		}
	}
	return value
}

func restartSpec(stamp string) map[string]any {
	return map[string]any{"template": map[string]any{"metadata": map[string]any{"annotations": map[string]any{restartAnnotation: stamp}}}}
}

// A narrow preview must not hide an admission-side rewrite. Hash the
// complete spec and meaningful object metadata, never just the visible
// fields. Exclude volatile bookkeeping and controller revision counters.
func (w workloadTarget) fingerprint(obj workload) [32]byte {
	meta := maps.Clone(obj.meta())
	for _, key := range []string{"resourceVersion", "generation", "managedFields", "creationTimestamp", "selfLink"} {
		delete(meta, key)
	}
	if annotations, ok := meta["annotations"].(map[string]any); ok {
		filtered := maps.Clone(annotations)
		counter := ""
		switch w.Resource {
		case "deployments":
			counter = "deployment.kubernetes.io/revision"
		case "daemonsets":
			counter = "deprecated.daemonset.template.generation"
		}
		if stamp, ok := filtered[counter].(string); counter != "" && ok {
			if n, err := strconv.ParseUint(stamp, 10, 64); err == nil && n > 0 && stamp == strconv.FormatUint(n, 10) {
				delete(filtered, counter)
			}
		}
		if len(filtered) > 0 {
			meta["annotations"] = filtered
		} else {
			delete(meta, "annotations")
		}
	}
	content := workload{"apiVersion": obj["apiVersion"], "kind": obj["kind"], "metadata": meta, "spec": obj.spec()}
	if w.mergeEdit() {
		// Bind hidden fields too, including ConfigMap data and binaryData.
		content = maps.Clone(obj)
		delete(content, "status")
		if labels, ok := meta["labels"].(map[string]any); ok && len(labels) == 0 {
			delete(meta, "labels")
		}
		content["metadata"] = meta
	}
	raw, _ := json.Marshal(content)
	return sha256.Sum256(raw)
}

// Apply the exact RFC 7386 change to a copy, keeping the original immutable.
func expectedFields(original, patch map[string]any) map[string]any {
	out := maps.Clone(original)
	if out == nil {
		out = make(map[string]any)
	}
	for key, value := range patch {
		if value == nil {
			delete(out, key)
		} else if nested, ok := value.(map[string]any); ok {
			out[key] = expectedFields(fields(original[key]), nested)
		} else {
			out[key] = value
		}
	}
	return out
}

func (w workloadTarget) exactPatch(original, result workload, body []byte) bool {
	patch := decodeWorkload(body)
	if patch == nil || (!w.mergeEdit() && patch.spec() == nil) || !preservesMetadata(original, result) {
		return false
	}
	expected := workload(expectedFields(original, patch))
	return w.fingerprint(expected) == w.fingerprint(result)
}

func (w workloadTarget) accepted(obj workload, want [32]byte) bool {
	if w.Action == "delete" {
		return true
	}
	return w.matches(obj) && w.fingerprint(obj) == want
}

// For Apply, fail closed if the normal display policy would replace or omit
// any field. Allow the one known, validated timestamp used by rollout restart.
func cleanManifest(obj workload) bool {
	raw, err := json.Marshal(obj)
	if err != nil || len(raw) > maxMutationBytes || bytes.Contains(raw, []byte(redacted)) {
		return false
	}
	check := decodeWorkload(raw)
	if check.restartTime() != "" {
		annotations := fields(fields(fields(check.spec()["template"])["metadata"])["annotations"])
		delete(annotations, restartAnnotation)
	}
	before, _ := json.Marshal(check)
	if !scrubObject(map[string]any(check), 0) {
		return false
	}
	after, _ := json.Marshal(check)
	return bytes.Equal(before, after)
}

func maskedWorkload() *problem {
	return blocked("protected", "该清单包含受保护或已遮盖的字段，无法安全编辑。请在原始受信任的清单中修改。")
}

func (w workloadTarget) display(obj workload) (string, *problem) {
	if w.Action == "scale" {
		count, ok := obj.spec()["replicas"].(json.Number)
		n, err := count.Int64()
		if !ok || err != nil || n < 0 || n > 2147483647 {
			return "", blocked("api", "无法核对工作负载的副本数。")
		}
	}
	projected := w.projection(obj)
	if w.Action == "apply" && !cleanManifest(projected) {
		return "", maskedWorkload()
	}
	raw, err := json.Marshal(projected)
	if err != nil {
		return "", blocked("api", "无法生成工作负载预览。")
	}
	text, err := yaml.JSONToYAML(raw)
	if err != nil || len(text) > maxMutationBytes {
		return "", blocked("config", "预览无法编码或超过 512 KiB。")
	}
	return string(text), nil
}

// Apply must not bypass protections enforced by the dedicated scale or
// delete controls. Check both the input and the server-defaulted result.
func checkApplyPolicy(original, edited workload) *problem {
	for _, key := range protectionKeys {
		old, exists := fields(original.meta()["labels"])[key]
		if exists && old != "false" && !reflect.DeepEqual(old, fields(edited.meta()["labels"])[key]) {
			return blocked("validation", "不能通过编辑 YAML 清除删除保护标签。")
		}
	}
	if raw, ok := edited.spec()["replicas"]; ok && !reflect.DeepEqual(raw, original.spec()["replicas"]) {
		count, ok := raw.(json.Number)
		n, err := count.Int64()
		if !ok || err != nil || n < 0 || n > maxReplicas || edited["kind"] == "DaemonSet" {
			return blocked("validation", "请核对工作负载类型，副本数须为 0 到 10,000 的整数。")
		}
	}
	return nil
}

func (w workloadTarget) applyBody(original workload) ([]byte, *problem) {
	invalid := blocked("validation", "请提供一份有效的 apps/v1 YAML 清单，不能重复字段或包含多个文档。")
	text := strings.TrimSpace(w.YAML)
	if text == "" || len(text) > maxMutationBytes || strings.Contains(text, redacted) {
		return nil, invalid
	}
	for i, line := range strings.Split(text, "\n") {
		if (i != 0 && strings.HasPrefix(line, "---")) || strings.HasPrefix(line, "...") {
			return nil, invalid
		}
	}
	raw, err := yaml.YAMLToJSONStrict([]byte(text))
	if err != nil || len(raw) > maxMutationBytes {
		return nil, invalid
	}
	edited := decodeWorkload(raw)
	if !w.matches(edited) || edited.version() != original.version() {
		return nil, staleMutation()
	}
	if bad := checkApplyPolicy(original, edited); bad != nil {
		return nil, bad
	}
	projected := w.projection(edited)
	if !reflect.DeepEqual(projected, edited) {
		return nil, blocked("validation", "只允许编辑 spec 和 metadata.labels，不能修改其他元数据或 status。")
	}
	if !cleanManifest(projected) {
		return nil, blocked("validation", "清单包含不能安全写入的敏感值或遮盖字段，请删除这些更改后重新预览。")
	}
	if _, ok := edited.spec()["template"].(map[string]any); !ok {
		return nil, invalid
	}
	return raw, nil
}

func (w workloadTarget) build(obj workload) ([]byte, string, *problem) {
	pre := map[string]any{"uid": w.UID, "resourceVersion": obj.version()}
	payload := map[string]any{"metadata": pre}
	var hint string
	switch w.Action {
	case "apply":
		if w.mergeEdit() {
			body, bad := w.mergeBody(obj)
			return body, w.editHint(), bad
		}
		body, bad := w.applyBody(obj)
		return body, "服务端 Apply 不强制夺取字段所有权。若需回滚，请以最新版本重新预览原始配置。", bad
	case "scale":
		if w.Replicas == nil || *w.Replicas < 0 || *w.Replicas > maxReplicas {
			return nil, "", blocked("validation", "副本数须为 0 到 10,000 的整数。")
		}
		original, err := strconv.Atoi(fmt.Sprint(obj.spec()["replicas"]))
		if err != nil || original < 0 {
			return nil, "", blocked("api", "无法确认原始副本数。")
		}
		payload["spec"] = map[string]any{"replicas": *w.Replicas}
		hint = fmt.Sprintf("如需回滚，请重新预览并恢复为 %d 个副本。", original)
		if *w.Replicas == 0 {
			hint = "缩容至 0 会停止全部副本。" + hint
		}
	case "restart":
		payload["spec"] = restartSpec(time.Now().UTC().Format(time.RFC3339Nano))
		hint = "重启将触发 Pod 滚动替换，无法撤回已发生的重启。请关注新副本就绪情况。"
	case "delete":
		payload = map[string]any{"apiVersion": "v1", "kind": "DeleteOptions", "preconditions": pre, "propagationPolicy": "Background"}
		hint = "删除将后台级联清理受控对象，无法撤销。恢复需要原始清单与数据备份。"
	}
	raw, err := json.Marshal(payload)
	if err != nil {
		return nil, "", blocked("config", "无法生成变更请求。")
	}
	return raw, hint, nil
}
