package main

import (
	"encoding/json"
	"maps"
	"reflect"
	"strings"
	"unicode"

	"k8s.io/apimachinery/pkg/util/validation"
	"sigs.k8s.io/yaml"
)

// No discovery or fallback. These routes only accept edits to existing
// objects. They do not use server-side Apply, which can create an object.
func (q mutationRequest) mergeEdit() bool {
	if q.Action != "apply" {
		return false
	}
	switch q.Resource {
	case "pods", "services", "ingresses", "replicasets", "jobs", "cronjobs", "persistentvolumeclaims", "configmaps":
		return true
	}
	return false
}

func (w workloadTarget) apiVersion() string {
	prefix := readRoutes[w.Resource].prefix
	return strings.TrimPrefix(strings.TrimPrefix(prefix, "/apis/"), "/api/")
}
func (w workloadTarget) apiGroup() string {
	if group, _, ok := strings.Cut(w.apiVersion(), "/"); ok {
		return group
	}
	return ""
}

func (w workloadTarget) editHint() string {
	switch w.Resource {
	case "pods":
		return "仅可修改标签以及普通容器和初始化容器的 image。保留容器名称、顺序和数量。控制器重建 Pod 后可能恢复原配置。"
	case "configmaps":
		return "仅可修改标签，data 和 binaryData 不显示且保持原样。"
	}
	if w.mergeEdit() {
		return "仅可修改显示的 spec 字段和标签，隐藏字段保持原样。不可变字段由 API 校验。"
	}
	return "仅编辑 spec 和标签。请保留原始对象标识及版本。"
}

// Hide whole top-level fields if the read policy would redact any child.
// Omitting only the sensitive child of an array could remove it on PATCH.
func visibleEditFields(source map[string]any) map[string]any {
	out := make(map[string]any)
	if len(source) == 0 {
		return out
	}
	raw, err := json.Marshal(source)
	if err != nil {
		return out
	}
	scrubbed := decodeWorkload(raw)
	if !scrubObject(map[string]any(scrubbed), 0) {
		return out
	}
	for key, value := range source {
		checked, ok := scrubbed[key]
		if ok && reflect.DeepEqual(checked, value) {
			out[key] = value
		}
	}
	return out
}

func (w workloadTarget) projectMerge(obj, projected workload) {
	projected.meta()["labels"] = visibleEditFields(fields(obj.meta()["labels"]))
	switch w.Resource {
	case "configmaps":
		// Do not expose, diff or merge the payload, even for immutable maps.
	case "pods":
		spec := make(map[string]any)
		for _, key := range []string{"containers", "initContainers"} {
			if group, ok := obj.spec()[key].([]any); ok {
				images := make([]any, len(group))
				for i, item := range group {
					c := fields(item)
					images[i] = map[string]any{"name": c["name"], "image": c["image"]}
				}
				spec[key] = images
			}
		}
		projected["spec"] = spec
	default:
		projected["spec"] = visibleEditFields(obj.spec())
	}
}

func overridesHidden(full, visible, edited map[string]any) bool {
	for key := range edited {
		_, exists := full[key]
		_, shown := visible[key]
		if exists && !shown {
			return true
		}
	}
	return false
}

// Compute only the reviewed changes, not a replacement of the projection.
// Arrays are atomic. Null in a patch is reserved for deleting an omitted key.
func mergeChanges(before, after map[string]any) map[string]any {
	diff := make(map[string]any)
	for key := range before {
		if _, ok := after[key]; !ok {
			diff[key] = nil
		}
	}
	for key, v := range after {
		old, exists := before[key]
		if exists && reflect.DeepEqual(old, v) {
			continue
		}
		if child, ok := v.(map[string]any); ok {
			diff[key] = mergeChanges(fields(old), child)
		} else {
			diff[key] = v
		}
	}
	return diff
}

func (w workloadTarget) mergeBody(original workload) ([]byte, *problem) {
	// The caller already checked the document count, expansion budget and
	// Kubernetes YAML semantics via lintYAML. Never reparse different bytes.
	text := yamlLineBreaks.Replace(strings.TrimPrefix(w.YAML, "\ufeff"))
	raw, err := yaml.YAMLToJSONStrict([]byte(text))
	if err != nil || len(raw) > maxMutationBytes || strings.Contains(text, redacted) {
		return nil, blocked("validation", "请提供单个完整的 YAML 对象，不能含遮盖值，转换后不能超过 512 KiB。")
	}
	edited := decodeWorkload(raw)
	if !w.matches(edited) || edited.version() != original.version() {
		return nil, staleMutation()
	}
	if bad := checkApplyPolicy(original, edited); bad != nil {
		return nil, bad
	}
	if _, exists := edited.meta()["labels"]; !exists {
		edited.meta()["labels"] = map[string]any{}
	}
	if !reflect.DeepEqual(w.projection(edited), edited) || !cleanManifest(edited) {
		return nil, blocked("validation", "清单含受保护字段、隐藏值或无效结构。"+w.editHint())
	}
	visible := w.projection(original)
	labels := fields(edited.meta()["labels"])
	if overridesHidden(fields(original.meta()["labels"]), fields(visible.meta()["labels"]), labels) ||
		overridesHidden(original.spec(), visible.spec(), edited.spec()) {
		return nil, blocked("protected", "不能通过添加同名字段覆盖已隐藏的内容。")
	}
	for key, value := range labels {
		s, ok := value.(string)
		if !ok || len(validation.IsQualifiedName(key)) != 0 || len(validation.IsValidLabelValue(s)) != 0 {
			return nil, blocked("validation", "标签名或标签值不合法。标签值必须是字符串，请用引号包裹数字或布尔值。")
		}
	}
	if w.Resource == "pods" {
		if bad := checkPodImages(original, edited); bad != nil {
			return nil, bad
		}
	}
	delta := mergeChanges(visible, edited)
	if len(delta) == 0 {
		return nil, blocked("validation", "清单没有变化。")
	}
	meta := fields(delta["metadata"])
	if meta == nil {
		meta = make(map[string]any)
	}
	meta["uid"], meta["resourceVersion"] = w.UID, original.version()
	delta["metadata"] = meta
	body, err := json.Marshal(delta)
	if err != nil || len(body) > maxMutationBytes {
		return nil, blocked("validation", "补丁过大或无法编码。")
	}
	return body, nil
}

func checkPodImages(original, edited workload) *problem {
	invalid := blocked("validation", "容器只能修改 image，请保留原有容器名称、数量及顺序。")
	for _, key := range []string{"containers", "initContainers"} {
		old, had := original.spec()[key].([]any)
		current, ok := edited.spec()[key].([]any)
		if had != ok || len(old) != len(current) || key == "containers" && len(old) == 0 {
			return invalid
		}
		for i, item := range current {
			name, _ := fields(item)["name"].(string)
			image, _ := fields(item)["image"].(string)
			if name == "" || name != fields(old[i])["name"] {
				return invalid
			}
			if image == "" || len(image) > 2048 || strings.IndexFunc(image, unicode.IsSpace) >= 0 || strings.IndexFunc(image, unicode.IsControl) >= 0 || strings.Contains(image, "://") {
				return blocked("validation", "镜像名称不能为空或包含空格、控制字符和 URL 协议。")
			}
		}
	}
	return nil
}

// A merge patch replaces an array in full. Rebuild changed container groups
// only at send time, from the exact UID/RV read in this phase. Neither the
// projection nor the pending plan stores env, command or other hidden values.
func (w workloadTarget) wirePatch(obj workload, safe []byte) ([]byte, *problem) {
	if w.Resource != "pods" || !w.mergeEdit() {
		return safe, nil
	}
	patch := decodeWorkload(safe)
	for key, value := range patch.spec() {
		if key != "containers" && key != "initContainers" {
			return nil, maskedWorkload()
		}
		images, ok := value.([]any)
		old, exists := obj.spec()[key].([]any)
		if !ok || !exists || len(images) != len(old) {
			return nil, staleMutation()
		}
		for i, image := range images {
			container := maps.Clone(fields(old[i]))
			if container == nil || fields(image)["name"] != container["name"] {
				return nil, staleMutation()
			}
			container["image"] = fields(image)["image"]
			images[i] = container
		}
	}
	body, err := json.Marshal(patch)
	if err != nil || len(body) > maxObjectBytes {
		return nil, blocked("validation", "完整的容器补丁过大，无法安全提交。")
	}
	return body, nil
}
