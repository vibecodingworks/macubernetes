package main

import (
	"crypto/hmac"
	"encoding/base64"
	"encoding/json"
	"maps"
	"slices"
	"strings"

	"k8s.io/apimachinery/pkg/util/validation"
)

type secretTarget struct {
	secretRequest
	live *activeClient
	path string
}

type opaqueObject struct {
	APIVersion, Kind, Type string
	Immutable              bool
	Data                   map[string][]byte
	StringData             rejectSecretData
	Metadata               struct {
		UID, ResourceVersion, Name, Namespace string
		OwnerReferences                       []json.RawMessage
		Finalizers                            []string
		DeletionTimestamp                     *string
		ManagedFields                         []struct{ Manager string }
		Labels, Annotations                   map[string]string
	}
	// DELETE can return Status rather than the deleted resource.
	Status  string
	Details struct{ Name, UID string }
}

func (o opaqueObject) wipe() {
	for _, v := range o.Data {
		clear(v)
	}
}
func (o opaqueObject) keys() []string {
	if len(o.Data) == 0 {
		return []string{}
	}
	return slices.Sorted(maps.Keys(o.Data))
}

func managedSecretMarker(key, value string) bool {
	key = strings.ToLower(key)
	value = strings.ToLower(value)
	for _, k := range protectionKeys {
		if key == k && value != "false" {
			return true
		}
	}
	switch key {
	case "heritage":
		return value == "helm" || value == "tiller"
	case "owner", "app.kubernetes.io/managed-by", "managed-by":
		if value == "helm" || value == "tiller" || key != "owner" && value != "kubectl" && value != "macubernetes" {
			return true
		}
	case "kubernetes.io/service-account.name", "kubernetes.io/service-account.uid", "kubernetes.io/legacy-token-last-used":
		return true
	}
	for _, prefix := range []string{"helm.sh/", "meta.helm.sh/", "cert-manager.io/", "external-secrets.io/", "reconcile.external-secrets.io/", "sealedsecrets.bitnami.com/", "argocd.argoproj.io/", "kustomize.toolkit.fluxcd.io/", "helm.toolkit.fluxcd.io/", "operator.openshift.io/", "kubernetes.io/service-account."} {
		if strings.HasPrefix(key, prefix) {
			return true
		}
	}
	return false
}

func validateOpaqueData(data map[string][]byte) *problem {
	if len(data) > 4096 {
		return blocked("validation", "此 Secret 的键数量超过 4,096。")
	}
	size := 0
	for k, v := range data {
		if len(validation.IsConfigMapKey(k)) != 0 {
			return blocked("validation", "Secret 键名无效。")
		}
		size += len(v)
		if size > 1<<20 {
			return blocked("validation", "Secret 总数据不能超过 1 MiB。")
		}
	}
	return nil
}

func (t secretTarget) validateObject(o opaqueObject, dryCreate bool) *problem {
	m := o.Metadata
	if o.APIVersion != "v1" || o.Kind != "Secret" || m.Name != t.Name || m.Namespace != t.Namespace ||
		(t.UID != "" && m.UID != t.UID) || (!dryCreate && (!extraUID.MatchString(m.UID) || m.ResourceVersion == "")) || len(m.ResourceVersion) > 256 {
		return secretStale()
	}
	if o.Type != "Opaque" || o.Immutable || m.DeletionTimestamp != nil || len(m.OwnerReferences) > 0 || len(m.Finalizers) > 0 {
		return secretProtected()
	}
	for _, markers := range []map[string]string{m.Labels, m.Annotations} {
		for key, value := range markers {
			if managedSecretMarker(key, value) {
				return secretProtected()
			}
		}
	}
	for _, record := range m.ManagedFields {
		manager := strings.ToLower(record.Manager)
		for _, marker := range []string{"helm", "tiller", "controller", "operator", "cert-manager", "external-secret", "sealed-secret", "argocd", "fluxcd"} {
			if strings.Contains(manager, marker) {
				return secretProtected()
			}
		}
	}
	return validateOpaqueData(o.Data)
}

// Ignore only server-generated metadata. The complete key/value map and
// labels/annotations must match the reviewed transformation exactly.
type opaqueState struct {
	Data        map[string][]byte `json:"data,omitempty"`
	Labels      map[string]string `json:"labels,omitempty"`
	Annotations map[string]string `json:"annotations,omitempty"`
}

func (o opaqueObject) state() opaqueState {
	return opaqueState{o.Data, o.Metadata.Labels, o.Metadata.Annotations}
}

type opaqueUpdate struct {
	patch   map[string][]byte
	desired opaqueState
	result  secretResult
}

func (u opaqueUpdate) wipe() {
	for _, v := range u.patch {
		clear(v)
	}
}

func (t secretTarget) prepare(obj opaqueObject) (opaqueUpdate, *problem) {
	u := opaqueUpdate{patch: make(map[string][]byte), desired: obj.state(), result: secretResponse("preview")}
	fail := func(bad *problem) (opaqueUpdate, *problem) { u.wipe(); return opaqueUpdate{}, bad }
	u.result.ResourceVersion = t.ResourceVersion
	u.result.Keys = obj.keys()
	if t.Action == "delete" {
		u.result.Removed = obj.keys()
		u.result.Hint = "删除无法撤销。请确认引用此 Secret 的应用已有替代配置。"
		return u, nil
	}
	u.desired.Data = maps.Clone(obj.Data)
	if u.desired.Data == nil {
		u.desired.Data = make(map[string][]byte)
	}
	size := 0
	for _, edit := range t.Edits {
		key := edit.Key
		if _, dup := u.patch[key]; dup || len(validation.IsConfigMapKey(key)) != 0 {
			return fail(blocked("validation", "键名无效或同一个键出现多次。"))
		}
		old, exists := obj.Data[key]
		if t.Action == "create" && edit.Operation != "add" {
			return fail(blocked("validation", "新建 Secret 仅允许添加键。"))
		}
		switch edit.Operation {
		case "remove":
			if !exists || edit.Value != nil && *edit.Value != "" {
				return fail(blocked("validation", "移除操作必须指定现有键且不携带值。"))
			}
			u.result.Removed = append(u.result.Removed, key)
			u.patch[key] = nil
			delete(u.desired.Data, key)
		case "add", "update":
			if exists != (edit.Operation == "update") {
				return fail(blocked("validation", "新增键已存在或待更新的键不存在。"))
			}
			if edit.Value == nil || len(*edit.Value) > base64.StdEncoding.EncodedLen(512<<10) || strings.ContainsAny(*edit.Value, "\r\n") {
				return fail(blocked("validation", "请提供有效的 Base64 键值，变更总量不能超过 512 KiB。"))
			}
			v, err := base64.StdEncoding.Strict().DecodeString(*edit.Value)
			size += len(v)
			if err != nil || size > 512<<10 {
				clear(v)
				return fail(blocked("validation", "Base64 键值无效或变更总量超过 512 KiB。"))
			}
			if exists && hmac.Equal(v, old) {
				clear(v)
				return fail(blocked("validation", "更新值未发生变化，请移除未修改的条目。"))
			}
			if v == nil {
				v = []byte{}
			}
			if exists {
				u.result.Updated = append(u.result.Updated, key)
			} else {
				u.result.Added = append(u.result.Added, key)
			}
			u.patch[key] = v
			u.desired.Data[key] = v
		default:
			return fail(blocked("validation", "不支持此键操作。"))
		}
	}
	if len(u.desired.Data) == 0 {
		return fail(blocked("validation", "至少保留一个键。若要删除整个 Secret，请使用删除操作。"))
	}
	if bad := validateOpaqueData(u.desired.Data); bad != nil {
		return fail(bad)
	}
	slices.Sort(u.result.Added)
	slices.Sort(u.result.Updated)
	slices.Sort(u.result.Removed)
	u.result.Hint = "预览只显示键名。确认前请核对本次输入，旧值不能自动恢复。"
	return u, nil
}
