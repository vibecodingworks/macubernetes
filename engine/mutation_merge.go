package main

import (
	"encoding/json"
	"fmt"
	"reflect"
	"regexp"
	"slices"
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
	case "deployments", "statefulsets", "daemonsets", "pods", "services", "ingresses", "replicasets", "jobs", "cronjobs", "persistentvolumeclaims", "configmaps":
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
		return "可编辑标签和普通文本 data。疑似凭据与 binaryData 会保留，键名见注释。不可变的 ConfigMap 只能修改标签。"
	case "deployments", "statefulsets", "daemonsets":
		return "可修改显示的 spec 字段和标签，包括镜像。含隐藏字段的容器组需保留名称、顺序及数量，隐藏内容保持原样。"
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
		if ok && reflect.DeepEqual(checked, value) && !hasRedactionMarker(value) {
			out[key] = value
		}
	}
	return out
}

func hasRedactionMarker(value any) bool {
	switch x := value.(type) {
	case string:
		return strings.Contains(x, redacted)
	case map[string]any:
		for key, item := range x {
			if strings.Contains(key, redacted) || hasRedactionMarker(item) {
				return true
			}
		}
	case []any:
		for _, item := range x {
			if hasRedactionMarker(item) {
				return true
			}
		}
	}
	return false
}

var configMapCredentialKey = regexp.MustCompile(`(?i)(^|[_.-])(password|passwd|secret|token|credential(s)?|authorization|cookie|kubeconfig)([_.-]|$)|(^|[_.-])(client|private|access|signing|tls|ssl|ca)[_.-]?key([_.-]|$)|\.(pem|key|p12|pfx|jks)$`)
var configMapURLCredentials = regexp.MustCompile(`(?i)://[^/\s@]+@`)

// A data entry can contain a configuration file. Preserve the whole entry
// when a recognizable credential assignment is embedded in ordinary text.
var configMapIdentityDoc = regexp.MustCompile(`(?im)(^|[ \t[{,;])["']?(?:[a-z0-9_.-]*[_.-])?(?:(?:client|private|access|signing|tls|ssl|ca)[_.-]?key(?:[_.-]data)?|client[_.-]?certificate[_.-]?data|auth[_.-]?provider|auths)["']?[ \t]*[:=]`)

func ordinaryConfigMapValue(key string, value any) bool {
	text, ok := value.(string)
	return ok && len(validation.IsConfigMapKey(key)) == 0 && !sensitiveKey.MatchString(key) &&
		!configMapCredentialKey.MatchString(key) && !sensitiveLine.MatchString(text) &&
		!configMapURLCredentials.MatchString(text) && !configMapIdentityDoc.MatchString(text) && !hasRedactionMarker(text)
}

type configMapData struct {
	Immutable bool              `json:"immutable"`
	Text      map[string]string `json:"text"`
	Protected []string          `json:"protected"`
	Binary    []string          `json:"binary"`
}

func configMapContents(obj workload) *configMapData {
	data := &configMapData{
		Immutable: obj["immutable"] == true, Text: make(map[string]string),
		Protected: []string{}, Binary: []string{},
	}
	for key, value := range fields(obj["data"]) {
		if ordinaryConfigMapValue(key, value) {
			data.Text[key] = value.(string)
		} else if len(validation.IsConfigMapKey(key)) == 0 {
			data.Protected = append(data.Protected, key)
		}
	}
	for key := range fields(obj["binaryData"]) {
		if len(validation.IsConfigMapKey(key)) == 0 {
			data.Binary = append(data.Binary, key)
		}
	}
	slices.Sort(data.Protected)
	slices.Sort(data.Binary)
	return data
}

func configMapEditData(obj workload) map[string]any {
	ordinary := make(map[string]any)
	if obj["immutable"] == true {
		return ordinary
	}
	for key, value := range fields(obj["data"]) {
		if ordinaryConfigMapValue(key, value) {
			ordinary[key] = value
		}
	}
	return ordinary
}

func configMapProtectedKeys(obj, projected workload) string {
	var notes strings.Builder
	for _, section := range []string{"data", "binaryData"} {
		var hidden []string
		for key := range fields(obj[section]) {
			if _, visible := fields(projected[section])[key]; !visible && len(validation.IsConfigMapKey(key)) == 0 {
				hidden = append(hidden, key)
			}
		}
		if len(hidden) == 0 {
			continue
		}
		slices.Sort(hidden)
		fmt.Fprintf(&notes, "# %s 有 %d 项受保护，保持原样：\n", section, len(hidden))
		for _, key := range hidden[:min(len(hidden), 40)] {
			fmt.Fprintf(&notes, "#   %s\n", key)
		}
		if len(hidden) > 40 {
			fmt.Fprintf(&notes, "#   另有 %d 项受保护\n", len(hidden)-40)
		}
	}
	if obj["immutable"] == true {
		notes.WriteString("# 此 ConfigMap 不可变，仅可修改标签。\n")
	}
	return notes.String()
}

func workloadTemplateEditFields(template map[string]any) map[string]any {
	visible := visibleEditFields(template)
	if meta := fields(template["metadata"]); meta != nil {
		visible["metadata"] = visibleEditFields(meta)
	}
	if spec := fields(template["spec"]); spec != nil {
		pod := visibleEditFields(spec)
		for _, key := range []string{"containers", "initContainers"} {
			if group, ok := spec[key].([]any); ok {
				shown := make([]any, len(group))
				for i, container := range group {
					shown[i] = visibleEditFields(fields(container))
				}
				pod[key] = shown
			}
		}
		visible["spec"] = pod
	}
	return visible
}

func (w workloadTarget) projectMerge(obj, projected workload) {
	projected.meta()["labels"] = visibleEditFields(fields(obj.meta()["labels"]))
	switch w.Resource {
	case "configmaps":
		projected["data"] = configMapEditData(obj)
	case "deployments", "statefulsets", "daemonsets":
		spec := visibleEditFields(obj.spec())
		if template := fields(obj.spec()["template"]); template != nil {
			spec["template"] = workloadTemplateEditFields(template)
		}
		projected["spec"] = spec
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

// Every partially shown map must remain in the document. For a partially
// shown array, each element remains bound to its original position and name.
// This also rejects overriding a hidden field with a structurally safe value.
func preservesHidden(full, visible, edited map[string]any) bool {
	for key := range edited {
		_, exists := full[key]
		_, shown := visible[key]
		if exists && !shown {
			return false
		}
	}
	for key, shown := range visible {
		old, exists := full[key]
		if !exists || reflect.DeepEqual(old, shown) {
			continue
		}
		switch value := shown.(type) {
		case map[string]any:
			changed := fields(edited[key])
			if changed == nil || !preservesHidden(fields(old), value, changed) {
				return false
			}
		case []any:
			original, ok := old.([]any)
			changed, valid := edited[key].([]any)
			if !ok || !valid || len(original) != len(value) || len(changed) != len(value) {
				return false
			}
			for i, item := range value {
				before, shown, after := fields(original[i]), fields(item), fields(changed[i])
				if after == nil || before["name"] == nil || before["name"] != after["name"] || !preservesHidden(before, shown, after) {
					return false
				}
			}
		}
	}
	return true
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
	if w.ConfigMapData != nil {
		edited := w.projection(original)
		edited["data"] = w.ConfigMapData
		return w.mergeObject(original, edited)
	}
	// The caller already checked the document count, expansion budget and
	// Kubernetes YAML semantics via lintYAML. Never reparse different bytes.
	text := yamlLineBreaks.Replace(strings.TrimPrefix(w.YAML, "\ufeff"))
	raw, err := yaml.YAMLToJSONStrict([]byte(text))
	if err != nil || len(raw) > maxMutationBytes {
		return nil, blocked("validation", "请提供单个 YAML 对象，转换后不能超过 512 KiB。")
	}
	if !w.FullDocument && strings.Contains(text, redacted) {
		return nil, blocked("validation", "清单包含受保护的占位值，无法用于此编辑方式。")
	}
	return w.mergeObject(original, decodeWorkload(raw))
}

func (w workloadTarget) mergeObject(original, edited workload) ([]byte, *problem) {
	if !w.matches(edited) || edited.version() != original.version() {
		return nil, staleMutation()
	}
	if w.FullDocument {
		return w.fromFullDraft(original, edited)
	}
	return w.mergeProjected(original, edited)
}

func (w workloadTarget) mergeProjected(original, edited workload) ([]byte, *problem) {
	if bad := checkApplyPolicy(original, edited); bad != nil {
		return nil, bad
	}
	if _, exists := edited.meta()["labels"]; !exists {
		edited.meta()["labels"] = map[string]any{}
	}
	if w.Resource == "configmaps" {
		if _, exists := edited["data"]; !exists {
			edited["data"] = map[string]any{}
		}
		if original["immutable"] == true && len(fields(edited["data"])) > 0 {
			return nil, blocked("protected", "此 ConfigMap 不可变，仅可修改标签。")
		}
		for key := range fields(edited["data"]) {
			if _, binary := fields(original["binaryData"])[key]; binary {
				return nil, blocked("protected", "data 中的键名不能与受保护的 binaryData 重复。")
			}
		}
	}
	if !reflect.DeepEqual(w.projection(edited), edited) || !w.cleanProjection(edited) {
		return nil, blocked("validation", "清单含受保护字段、隐藏值或无效结构。"+w.editHint())
	}
	visible := w.projection(original)
	labels := fields(edited.meta()["labels"])
	if !preservesHidden(fields(original.meta()["labels"]), fields(visible.meta()["labels"]), labels) ||
		!preservesHidden(original.spec(), visible.spec(), edited.spec()) ||
		!preservesHidden(fields(original["data"]), fields(visible["data"]), fields(edited["data"])) {
		return nil, blocked("protected", "不能删除含隐藏内容的区块，也不能覆盖受保护字段。")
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

// A merge patch replaces an array in full. Rebuild partially shown container
// groups from this phase's exact UID/RV. The pending plan has no hidden values.
func (w workloadTarget) wirePatch(obj workload, safe []byte) ([]byte, *problem) {
	if !w.mergeEdit() {
		return safe, nil
	}
	spec, visible, arrays := obj.spec(), w.projection(obj).spec(), []string{"containers", "initContainers"}
	patch := decodeWorkload(safe)
	changes := patch.spec()
	if w.Resource != "pods" {
		switch w.Resource {
		case "deployments", "statefulsets", "daemonsets":
			templateSpec := func(o map[string]any) map[string]any { return fields(fields(o["template"])["spec"]) }
			spec, visible, changes = templateSpec(spec), templateSpec(visible), templateSpec(changes)
		default:
			return safe, nil
		}
	}
	for _, key := range arrays {
		value, changed := changes[key]
		if !changed || reflect.DeepEqual(spec[key], visible[key]) {
			continue
		}
		after, ok := value.([]any)
		before, exists := spec[key].([]any)
		shown, projected := visible[key].([]any)
		if !ok || !exists || !projected || len(after) != len(before) || len(after) != len(shown) {
			return nil, staleMutation()
		}
		for i, item := range after {
			old, edited := fields(before[i]), fields(item)
			if old == nil || old["name"] != edited["name"] || !preservesHidden(old, fields(shown[i]), edited) {
				return nil, staleMutation()
			}
			after[i] = expectedFields(old, mergeChanges(fields(shown[i]), edited))
		}
	}
	body, err := json.Marshal(patch)
	if err != nil || len(body) > maxObjectBytes {
		return nil, blocked("validation", "完整的容器补丁过大，无法安全提交。")
	}
	return body, nil
}
