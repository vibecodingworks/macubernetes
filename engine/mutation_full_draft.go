package main

import (
	"encoding/json"
	"maps"
	"reflect"

	"sigs.k8s.io/yaml"
)

func withoutManagedFields(obj workload) workload {
	out := maps.Clone(obj)
	meta := maps.Clone(obj.meta())
	delete(meta, "managedFields")
	out["metadata"] = meta
	return out
}

func (w workloadTarget) fullDraftHint(obj workload) string {
	switch w.Resource {
	case "configmaps":
		if obj["immutable"] == true {
			return "此 ConfigMap 不可变，仅允许编辑标签。"
		}
		return "可编辑标签和 data 中的普通文本。疑似凭据、binaryData 及其他字段需保持原值。"
	case "pods":
		return "可编辑标签和现有容器的 image。其他字段需保持原值。控制器重建 Pod 后可能恢复原配置。"
	}
	return "可编辑标签和受支持的 spec 字段。状态、对象标识及受保护字段需保持原值。"
}

func (w workloadTarget) fullDraft(obj workload) (string, *problem) {
	raw, err := json.Marshal(withoutManagedFields(obj))
	if err != nil || len(raw) > maxMutationBytes {
		return "", blocked("config", "完整 YAML 超过 512 KiB 或无法编码。")
	}
	text, err := yaml.JSONToYAML(raw)
	if err != nil || len(text) > maxMutationBytes {
		return "", blocked("config", "完整 YAML 超过 512 KiB 或无法编码。")
	}
	return string(text), nil
}

// The full editor can display protected fields. The only patch persisted in
// the plan is the same limited projection reviewed by the guarded editor.
func (w workloadTarget) fromFullDraft(original, draft workload) ([]byte, *problem) {
	safe, bad := w.mergeProjected(original, w.projection(draft))
	if bad != nil {
		return nil, bad
	}
	wire, bad := w.wirePatch(original, safe)
	if bad != nil {
		return nil, bad
	}
	patch := decodeWorkload(wire)
	if patch == nil {
		return nil, blocked("validation", "无法核对完整 YAML 中的改动。")
	}
	expected := workload(expectedFields(withoutManagedFields(original), patch))
	if !reflect.DeepEqual(w.canonicalDraft(expected), w.canonicalDraft(draft)) {
		return nil, blocked("protected", "完整 YAML 中修改了当前不支持写入的字段。请保留这些字段原值。")
	}
	return safe, nil
}

func (w workloadTarget) canonicalDraft(obj workload) workload {
	out := maps.Clone(obj)
	meta := maps.Clone(obj.meta())
	if labels, ok := meta["labels"].(map[string]any); ok && len(labels) == 0 {
		delete(meta, "labels")
	}
	out["metadata"] = meta
	if data, ok := obj["data"].(map[string]any); w.Resource == "configmaps" && ok && len(data) == 0 {
		delete(out, "data")
	}
	return out
}
