package main

import (
	"context"
	"encoding/json"
	"sort"
	"strings"

	"k8s.io/apimachinery/pkg/util/validation"
)

const definitionResource = "customresourcedefinitions"

type customResourceQuery struct {
	Profile    Profile `json:"profile"`
	CRD        string  `json:"crd"`
	CRDUID     string  `json:"crdUID"`
	Namespace  string  `json:"namespace"`
	Name       string  `json:"name"`
	UID        string  `json:"uid"`
	APIVersion string  `json:"apiVersion"`
}

type customResourceRoute struct {
	APIVersion string `json:"apiVersion"`
	Kind       string `json:"kind"`
	Scope      string `json:"scope"`
	Resource   string `json:"resource"`
	listKind   string
}

type customResourceListResult struct {
	catalogResult
	customResourceRoute
}

type customObject struct {
	APIVersion, Kind string
	Metadata         objectMeta
}

func (q customResourceQuery) definition(ctx context.Context, k *kube) (customResourceRoute, *problem) {
	var route customResourceRoute
	if len(validation.IsDNS1123Subdomain(q.CRD)) != 0 || !validCustomUID(q.CRDUID) {
		return route, blocked("config", "请从列表中重新选择有效的自定义资源定义。")
	}
	definition := readRoutes[definitionResource]
	data, bad := k.documentBytes(ctx, k.base+definition.prefix+"/"+definitionResource+"/"+q.CRD, definitionResource)
	if bad != nil {
		return route, bad
	}
	type names struct{ Plural, Kind, ListKind string }
	var crd struct {
		customObject
		Spec struct {
			Group, Scope string
			Names        names
			Versions     []struct {
				Name            string
				Served, Storage bool
			}
		}
		Status struct {
			AcceptedNames names
			Conditions    []struct{ Type, Status string }
		}
	}
	if json.Unmarshal(data, &crd) != nil || crd.Kind != definition.kind || crd.APIVersion != "apiextensions.k8s.io/v1" {
		return route, blocked("api", "API 返回的自定义资源定义格式异常。")
	}
	if crd.Metadata.UID != q.CRDUID || crd.Metadata.Name != q.CRD || crd.Metadata.Namespace != "" || crd.Metadata.DeletionTimestamp != nil {
		return route, blocked("stale", "自定义资源定义已被替换或正在删除，请刷新列表。")
	}
	established := false
	for _, condition := range crd.Status.Conditions {
		if condition.Type == "Established" && condition.Status == "True" {
			established = true
		}
		if condition.Type == "NamesAccepted" && condition.Status == "False" {
			return route, blocked("api", "自定义资源定义的资源名称尚未注册。")
		}
	}
	if !established {
		return route, blocked("api", "自定义资源定义尚未就绪，请稍后刷新。")
	}
	spec := crd.Spec
	accepted := crd.Status.AcceptedNames
	if accepted.Plural == "" {
		accepted = spec.Names
	}
	if len(validation.IsDNS1123Subdomain(spec.Group)) != 0 || len(validation.IsDNS1035Label(accepted.Plural)) != 0 ||
		accepted.Plural+"."+spec.Group != q.CRD || accepted.Plural != spec.Names.Plural ||
		accepted.Kind != spec.Names.Kind || !validCustomKind(accepted.Kind) ||
		(spec.Scope != "Namespaced" && spec.Scope != "Cluster") {
		return route, blocked("api", "自定义资源定义的资源地址或作用域异常。")
	}
	version := ""
	for _, candidate := range spec.Versions {
		if !candidate.Served {
			continue
		}
		if len(validation.IsDNS1035Label(candidate.Name)) != 0 {
			return route, blocked("api", "自定义资源定义的服务版本异常。")
		}
		if candidate.Storage || version == "" {
			version = candidate.Name
		}
		if candidate.Storage {
			break
		}
	}
	if version == "" {
		return route, blocked("api", "此自定义资源定义没有可读取的版本。")
	}
	listKind := firstText(accepted.ListKind, accepted.Kind+"List")
	if !validCustomKind(listKind) {
		return route, blocked("api", "自定义资源定义的列表类型异常。")
	}
	return customResourceRoute{APIVersion: spec.Group + "/" + version, Kind: accepted.Kind, Scope: spec.Scope, Resource: accepted.Plural, listKind: listKind}, nil
}

func validCustomKind(kind string) bool {
	return len(validation.IsDNS1035Label(strings.ToLower(kind))) == 0
}

func validCustomUID(uid string) bool {
	return uid != "" && len(uid) <= 128
}

func (q customResourceQuery) target(k *kube, route customResourceRoute, single bool) (string, string, *problem) {
	ns := q.Namespace
	if ns == "" {
		ns = q.Profile.Namespace
	}
	if q.Profile.Namespace != "" && ns != q.Profile.Namespace {
		return "", "", blocked("config", "请求超出此连接的命名空间范围。")
	}
	if route.Scope == "Cluster" && ns != "" {
		return "", "", blocked("config", "命名空间限定的请求不能读取集群级自定义资源。")
	}
	endpoint := k.base + "/apis/" + route.APIVersion
	if ns != "" {
		if len(validation.IsDNS1123Label(ns)) != 0 {
			return "", "", blocked("config", "命名空间格式无效。")
		}
		endpoint += "/namespaces/" + ns
	}
	endpoint += "/" + route.Resource
	if single {
		if !validCustomUID(q.UID) || len(validation.IsDNS1123Subdomain(q.Name)) != 0 || (route.Scope == "Namespaced" && ns == "") {
			return "", "", blocked("config", "请从列表中重新选择有效的自定义资源对象。")
		}
		if q.APIVersion != "" && q.APIVersion != route.APIVersion {
			return "", "", blocked("stale", "自定义资源的服务版本已变化，请刷新实例列表。")
		}
		endpoint += "/" + q.Name
	}
	return endpoint, ns, nil
}

func (q customResourceQuery) verifyDefinition(ctx context.Context, k *kube, route customResourceRoute) *problem {
	current, bad := q.definition(ctx, k)
	if bad != nil {
		return bad
	}
	if current != route {
		return blocked("stale", "自定义资源的服务版本已变化，请刷新实例列表。")
	}
	return nil
}

func (s *server) customResourceList(ctx context.Context, q customResourceQuery) customResourceListResult {
	result, bad := readOnline(ctx, s, q.Profile, func(ctx context.Context, k *kube) (customResourceListResult, *problem) {
		var result customResourceListResult
		route, bad := q.definition(ctx, k)
		if bad != nil {
			return result, bad
		}
		endpoint, ns, bad := q.target(k, route, false)
		if bad != nil {
			return result, bad
		}
		rows := make([]catalogItem, 0)
		seenUIDs, seenNames := map[string]bool{}, map[string]bool{}
		bad = readPages(ctx, k, endpoint, route.listKind, route.Kind, q.CRD, func(obj customObject) *problem {
			m := obj.Metadata
			validNamespace := m.Namespace == ""
			if route.Scope == "Namespaced" {
				validNamespace = len(validation.IsDNS1123Label(m.Namespace)) == 0 && (ns == "" || ns == m.Namespace)
			}
			key := m.Namespace + "/" + m.Name
			if obj.APIVersion != route.APIVersion || obj.Kind != route.Kind || !validNamespace ||
				!validCustomUID(m.UID) || len(validation.IsDNS1123Subdomain(m.Name)) != 0 || seenUIDs[m.UID] || seenNames[key] {
				return blocked("api", "自定义资源列表的类型、身份或命名空间异常，请刷新。")
			}
			seenUIDs[m.UID], seenNames[key] = true, true
			row := catalogItem{UID: m.UID, Name: m.Name, Namespace: m.Namespace}
			if !m.CreationTimestamp.IsZero() {
				row.Created = m.CreationTimestamp.Unix()
			}
			if m.DeletionTimestamp != nil {
				row.Status = "Terminating"
			}
			rows = append(rows, row)
			return nil
		})
		if bad != nil {
			return result, bad
		}
		if bad = q.verifyDefinition(ctx, k, route); bad != nil {
			return result, bad
		}
		sort.Slice(rows, func(i, j int) bool {
			if rows[i].Name != rows[j].Name {
				return rows[i].Name < rows[j].Name
			}
			return rows[i].Namespace < rows[j].Namespace
		})
		return customResourceListResult{catalogResult: catalogResult{Items: rows}, customResourceRoute: route}, nil
	})
	if bad != nil {
		result.catalogResult = catalogResult{Items: []catalogItem{}, Stage: bad.stage, Error: bad.message}
	}
	return result
}

func (s *server) customResourceDocument(ctx context.Context, q customResourceQuery) textResult {
	result, bad := readOnline(ctx, s, q.Profile, func(ctx context.Context, k *kube) (textResult, *problem) {
		route, bad := q.definition(ctx, k)
		if bad != nil {
			return textResult{}, bad
		}
		endpoint, ns, bad := q.target(k, route, true)
		if bad != nil {
			return textResult{}, bad
		}
		data, bad := k.documentBytes(ctx, endpoint, q.CRD)
		if bad != nil {
			return textResult{}, bad
		}
		var obj customObject
		if json.Unmarshal(data, &obj) != nil || obj.APIVersion != route.APIVersion || obj.Kind != route.Kind {
			return textResult{}, blocked("api", "API 返回的自定义资源类型或格式异常。")
		}
		if obj.Metadata.UID != q.UID || obj.Metadata.Name != q.Name || obj.Metadata.Namespace != ns {
			return textResult{}, blocked("stale", "对象已被替换，请刷新实例列表并重新选择。")
		}
		if bad = q.verifyDefinition(ctx, k, route); bad != nil {
			return textResult{}, bad
		}
		return renderDocument(data, "")
	})
	if bad != nil {
		return textResult{Stage: bad.stage, Error: bad.message, ReadDenied: bad.readDenied}
	}
	return result
}
