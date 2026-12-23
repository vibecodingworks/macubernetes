package main

import (
	"context"
	"fmt"
	"net/url"
	"sort"
	"strings"
	"time"
)

// This handle exists only while the matching subscription is online. It
// borrows the Kubernetes client with its original TLS, credentials and tunnel.
type activeClient struct {
	profile  Profile
	lifetime context.Context
	client   *kube
}

type resourceItem struct {
	Name    string `json:"name"`
	Status  string `json:"status"`
	IP      string `json:"ip"`
	Version string `json:"version"`
	Roles   string `json:"roles"`
	OS      string `json:"os"`
	Created int64  `json:"created"`
}

type resourceResult struct {
	Items []resourceItem `json:"items"`
	Error string         `json:"error"`
	Stage string         `json:"stage"`
}

func resourceError(stage, message string) resourceResult {
	return resourceResult{Items: []resourceItem{}, Stage: stage, Error: message}
}

func (s *server) currentClient(p Profile) *activeClient {
	s.mu.Lock()
	defer s.mu.Unlock()
	live := s.active[p.ID].live
	if live == nil || p.ID == "" || live.profile != p || live.lifetime.Err() != nil {
		return nil
	}
	return live
}

const listTimeout = 9 * time.Second

func (s *server) resources(parent context.Context, p Profile, resource string) resourceResult {
	live := s.currentClient(p)
	if live == nil {
		return resourceError("session", "连接未就绪或配置已更改，请等待集群重新连接。")
	}
	// The deadline covers the entire paginated list. Ending this RPC must not
	// cancel the subscription or any concurrent query for another resource.
	ctx, cancel := context.WithTimeout(parent, listTimeout)
	defer cancel()
	stop := context.AfterFunc(live.lifetime, cancel)
	defer stop()
	rows, bad := live.client.resourceList(ctx, resource)
	// Recheck pointer identity after all I/O, even when reconnect used an
	// identical profile. An earlier response must not replace a newer snapshot.
	if s.currentClient(p) != live {
		return resourceError("session", "连接已经切换，请刷新当前资源列表。")
	}
	if ctx.Err() != nil {
		return resourceError("api", "资源请求已取消或超时，请稍后刷新。")
	}
	if bad != nil {
		return resourceError(bad.stage, bad.message)
	}
	return resourceResult{Items: rows}
}

// Only retain the columns needed for cluster-scoped resources. Do not return
// labels, annotations or the full Kubernetes objects over the local RPC.
type clusterObject struct {
	Metadata struct {
		Name              string
		Labels            map[string]string
		CreationTimestamp time.Time
		DeletionTimestamp *time.Time
	}
	Spec   struct{ Unschedulable bool }
	Status struct {
		Phase      string
		NodeInfo   struct{ KubeletVersion, OSImage, OperatingSystem string }
		Addresses  []struct{ Type, Address string }
		Conditions []struct{ Type, Status string }
	}
}

func (r clusterObject) item(resource string) resourceItem {
	out := resourceItem{Name: r.Metadata.Name}
	if !r.Metadata.CreationTimestamp.IsZero() {
		out.Created = r.Metadata.CreationTimestamp.Unix()
	}
	if resource == "namespaces" {
		out.Status = r.Status.Phase
		if r.Metadata.DeletionTimestamp != nil {
			out.Status = "Terminating"
		}
		return out
	}
	out.Status = "Unknown"
	for _, c := range r.Status.Conditions {
		if c.Type == "Ready" {
			switch c.Status {
			case "True":
				out.Status = "Ready"
			case "False":
				out.Status = "NotReady"
			}
			break
		}
	}
	if r.Spec.Unschedulable {
		out.Status += ", SchedulingDisabled"
	}
	for _, a := range r.Status.Addresses {
		if a.Address == "" {
			continue
		}
		if a.Type == "InternalIP" {
			out.IP = a.Address
			break
		}
		if a.Type == "ExternalIP" && out.IP == "" {
			out.IP = a.Address
		}
	}
	out.Version = r.Status.NodeInfo.KubeletVersion
	out.OS = r.Status.NodeInfo.OSImage
	if out.OS == "" {
		out.OS = r.Status.NodeInfo.OperatingSystem
	}
	seen := map[string]bool{}
	var roles []string
	for label, value := range r.Metadata.Labels {
		role, matched := strings.CutPrefix(label, "node-role.kubernetes.io/")
		if label == "kubernetes.io/role" {
			role, matched = value, true
		}
		if matched && role != "" && !seen[role] {
			seen[role] = true
			roles = append(roles, role)
		}
	}
	sort.Strings(roles)
	out.Roles = strings.Join(roles, ", ")
	return out
}

func (k *kube) resourceList(ctx context.Context, resource string) ([]resourceItem, *problem) {
	var kind, title string
	switch resource {
	case "nodes":
		kind, title = "NodeList", "节点"
	case "namespaces":
		kind, title = "NamespaceList", "命名空间"
	default:
		return nil, blocked("api", "未知资源类型。")
	}
	endpoint := k.base + "/api/v1/" + resource
	params := url.Values{"limit": {"300"}}
	names := make(map[string]bool)
	rows := make([]resourceItem, 0)
	version := ""
	for i := 0; i < 100; i++ {
		var page struct {
			Kind     string
			Metadata struct{ Continue, ResourceVersion string }
			Items    []clusterObject
		}
		if bad := k.read(ctx, endpoint+"?"+params.Encode(), listTimeout, &page); bad != nil {
			switch {
			case bad.stage == "rbac":
				return nil, blocked("rbac", fmt.Sprintf("当前身份没有列出%s的集群级权限（403，list %s）。", title, resource))
			case bad == expiredVersion:
				return nil, transient("api", title+"分页已过期，请刷新列表。")
			default:
				return nil, bad
			}
		}
		if page.Kind != kind || page.Items == nil {
			return nil, blocked("api", "API 未返回有效的 "+kind+"。")
		}
		if i > 0 && page.Metadata.ResourceVersion != version {
			return nil, transient("api", title+"分页版本不一致，请刷新列表。")
		}
		version = page.Metadata.ResourceVersion
		if len(rows)+len(page.Items) > 20000 {
			return nil, blocked("api", title+"列表超过 20,000 条限制。")
		}
		for _, object := range page.Items {
			name := object.Metadata.Name
			if name == "" || names[name] {
				return nil, transient("api", title+"列表中有缺失或重复的名称，请刷新。")
			}
			names[name] = true
			rows = append(rows, object.item(resource))
		}
		if page.Metadata.Continue == "" {
			sort.Slice(rows, func(i, j int) bool { return rows[i].Name < rows[j].Name })
			return rows, nil
		}
		if params.Get("continue") == page.Metadata.Continue {
			return nil, transient("api", title+"分页标记重复，请刷新列表。")
		}
		params.Set("continue", page.Metadata.Continue)
	}
	return nil, blocked("api", title+"分页过多，已停止请求。")
}
