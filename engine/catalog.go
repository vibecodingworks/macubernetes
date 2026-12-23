package main

import (
	"context"
	"encoding/json"
	"fmt"
	"sort"
	"strconv"
	"strings"
	"time"

	"k8s.io/apimachinery/pkg/util/validation"
)

type readQuery struct {
	Profile       Profile `json:"profile"`
	Resource      string  `json:"resource"`
	Namespace     string  `json:"namespace"`
	Name          string  `json:"name"`
	UID           string  `json:"uid"`
	Container     string  `json:"container"`
	Previous      bool    `json:"previous"`
	Tail          *int    `json:"tail"`
	ConfigMapData bool    `json:"configMapData"`
}

type catalogItem struct {
	UID       string   `json:"uid"`
	Name      string   `json:"name"`
	Namespace string   `json:"namespace"`
	Status    string   `json:"status"`
	Detail    string   `json:"detail"`
	Ready     string   `json:"ready"`
	Created   int64    `json:"created"`
	CPUMillis *float64 `json:"cpuMillis,omitempty"`
	MemoryMiB *float64 `json:"memoryMiB,omitempty"`
}
type catalogResult struct {
	Items []catalogItem `json:"items"`
	Error string        `json:"error"`
	Stage string        `json:"stage"`
}

type readRoute struct{ prefix, kind string }

// No discovery-based fallback: credentials, arbitrary paths, and write or
// streaming subresources are deliberately outside this list of GET routes.
var readRoutes = map[string]readRoute{
	"pods":                      {"/api/v1", "Pod"},
	"services":                  {"/api/v1", "Service"},
	"events":                    {"/api/v1", "Event"},
	"deployments":               {"/apis/apps/v1", "Deployment"},
	"statefulsets":              {"/apis/apps/v1", "StatefulSet"},
	"daemonsets":                {"/apis/apps/v1", "DaemonSet"},
	"replicasets":               {"/apis/apps/v1", "ReplicaSet"},
	"jobs":                      {"/apis/batch/v1", "Job"},
	"cronjobs":                  {"/apis/batch/v1", "CronJob"},
	"ingresses":                 {"/apis/networking.k8s.io/v1", "Ingress"},
	"podmetrics":                {"/apis/metrics.k8s.io/v1beta1", "PodMetrics"},
	"configmaps":                {"/api/v1", "ConfigMap"},
	"persistentvolumeclaims":    {"/api/v1", "PersistentVolumeClaim"},
	"persistentvolumes":         {"/api/v1", "PersistentVolume"},
	"storageclasses":            {"/apis/storage.k8s.io/v1", "StorageClass"},
	"roles":                     {"/apis/rbac.authorization.k8s.io/v1", "Role"},
	"rolebindings":              {"/apis/rbac.authorization.k8s.io/v1", "RoleBinding"},
	"clusterroles":              {"/apis/rbac.authorization.k8s.io/v1", "ClusterRole"},
	"clusterrolebindings":       {"/apis/rbac.authorization.k8s.io/v1", "ClusterRoleBinding"},
	"customresourcedefinitions": {"/apis/apiextensions.k8s.io/v1", "CustomResourceDefinition"},
}

func (q readQuery) target(k *kube, single bool) (string, string, *problem) {
	route, ok := readRoutes[q.Resource]
	if !ok || (!single && q.Resource == "pods") || (single && q.Resource == "podmetrics") {
		return "", "", blocked("config", "不支持此资源。")
	}
	ns := q.Namespace
	// This definition list is API metadata for choosing namespaced custom
	// resources. A fixed namespace still applies to every custom object GET.
	definitionList := q.Resource == "customresourcedefinitions" && !single && ns == ""
	if ns == "" && !definitionList {
		ns = q.Profile.Namespace
	}
	if q.Profile.Namespace != "" && ns != q.Profile.Namespace && !definitionList {
		return "", "", blocked("config", "请求超出此连接的命名空间范围。")
	}
	if route.clusterScoped() && ns != "" {
		return "", "", blocked("config", "命名空间限定的连接不能读取集群级资源。")
	}
	endpoint := k.base + route.prefix
	if ns != "" {
		if len(validation.IsDNS1123Label(ns)) != 0 {
			return "", "", blocked("config", "命名空间格式无效。")
		}
		endpoint += "/namespaces/" + ns
	}
	if q.Resource == "podmetrics" {
		endpoint += "/pods"
	} else {
		endpoint += "/" + q.Resource
	}
	if single {
		if (!route.clusterScoped() && ns == "") || q.UID == "" || len(q.UID) > 128 || !route.validName(q.Name) {
			return "", "", blocked("config", "请从列表中重新选择有效的资源对象。")
		}
		endpoint += "/" + q.Name
	}
	return endpoint, ns, nil
}

type objectMeta struct {
	Name, Namespace, UID string
	CreationTimestamp    time.Time
	DeletionTimestamp    *time.Time
}

type catalogObject struct {
	catalogFields
	Metadata objectMeta
	Spec     struct {
		catalogStorageSpec
		Replicas, Completions *int
		Suspend, Paused       bool
		Template              struct {
			Spec struct{ Containers []struct{ Image string } }
		}
		Type, ClusterIP, ExternalName, IngressClassName, Schedule string
		Ports                                                     []struct {
			Port     int
			Protocol string
		}
		Rules []struct{ Host string }
	}
	Status struct {
		Phase                                                         string
		Capacity                                                      map[string]string
		ReadyReplicas, NumberReady, DesiredNumberScheduled, Succeeded int
		Active                                                        activity
		Conditions                                                    []struct{ Type, Status string }
		LoadBalancer                                                  struct {
			Ingress []struct{ IP, Hostname string }
		}
	}
	Type, Reason, Message string
	Count                 int
	InvolvedObject        struct{ Kind, Name string }
}

// A Job's status.active is a count, while a CronJob returns object references.
type activity int

func (a *activity) UnmarshalJSON(data []byte) error {
	if len(data) > 0 && data[0] == '[' {
		var refs []struct{}
		if err := json.Unmarshal(data, &refs); err != nil {
			return err
		}
		*a = activity(len(refs))
		return nil
	}
	var n int
	if err := json.Unmarshal(data, &n); err != nil {
		return err
	}
	*a = activity(n)
	return nil
}

func (c catalogObject) condition(name, status string) bool {
	for _, v := range c.Status.Conditions {
		if v.Type == name && v.Status == status {
			return true
		}
	}
	return false
}
func (c catalogObject) item(resource string) catalogItem {
	m, s, t := c.Metadata, c.Spec, c.Status
	row := catalogItem{UID: m.UID, Name: m.Name, Namespace: m.Namespace}
	if !m.CreationTimestamp.IsZero() {
		row.Created = m.CreationTimestamp.Unix()
	}
	var images, addresses []string
	for _, x := range s.Template.Spec.Containers {
		images = append(images, x.Image)
	}
	for _, x := range t.LoadBalancer.Ingress {
		addresses = append(addresses, firstText(x.IP, x.Hostname))
	}
	switch resource {
	case "podmetrics":
		row = c.metricsRow(row)
	case "configmaps", "persistentvolumes", "persistentvolumeclaims", "storageclasses", "customresourcedefinitions", "roles", "rolebindings", "clusterroles", "clusterrolebindings":
		c.describe(resource, &row)
	case "services":
		row.Status = firstText(s.Type, "ClusterIP")
		row.Detail = firstText(strings.Join(addresses, ", "), s.ExternalName, s.ClusterIP)
		var ports []string
		for _, port := range s.Ports {
			ports = append(ports, fmt.Sprintf("%d/%s", port.Port, firstText(port.Protocol, "TCP")))
		}
		row.Ready = strings.Join(ports, ", ")
	case "ingresses":
		row.Status = firstText(s.IngressClassName, "Default")
		row.Ready = strings.Join(addresses, ", ")
		var hosts []string
		for _, r := range s.Rules {
			hosts = append(hosts, firstText(r.Host, "*"))
		}
		row.Detail = firstText(strings.Join(hosts, ", "), "*")
	case "events":
		row.Status = c.Type
		row.Ready = strconv.Itoa(max(1, c.Count))
		row.Detail = strings.Trim(c.InvolvedObject.Kind+"/"+c.InvolvedObject.Name, "/") + " · " + c.Reason + " · " + redactText(c.Message)
	case "cronjobs":
		row.Status = "Scheduled"
		if s.Suspend {
			row.Status = "Suspended"
		}
		row.Ready = strconv.Itoa(int(t.Active))
		row.Detail = s.Schedule
	case "jobs":
		row.Status = "Running"
		switch {
		case c.condition("Failed", "True"):
			row.Status = "Failed"
		case c.condition("Complete", "True"):
			row.Status = "Complete"
		case s.Suspend:
			row.Status = "Suspended"
		}
		row.Ready = fmt.Sprintf("%d/%d", t.Succeeded, defaultOne(s.Completions))
		row.Detail = strings.Join(images, ", ")
	default:
		have, want := t.ReadyReplicas, defaultOne(s.Replicas)
		if resource == "daemonsets" {
			have, want = t.NumberReady, t.DesiredNumberScheduled
		}
		switch {
		case s.Paused:
			row.Status = "Paused"
		case c.condition("ReplicaFailure", "True") || c.condition("Progressing", "False"):
			row.Status = "Degraded"
		case want == 0 && have == 0:
			row.Status = "ScaledDown"
		case have == want:
			row.Status = "Ready"
		default:
			row.Status = "Progressing"
		}
		row.Ready = fmt.Sprintf("%d/%d", have, want)
		row.Detail = strings.Join(images, ", ")
	}
	if m.DeletionTimestamp != nil {
		row.Status = "Terminating"
	}
	row.Detail = summary(row.Detail, 384)
	row.Ready = summary(row.Ready, 128)
	row.Status = summary(row.Status, 64)
	return row
}
func defaultOne(v *int) int {
	if v == nil {
		return 1
	}
	return *v
}
func firstText(values ...string) string {
	for _, s := range values {
		if s != "" {
			return s
		}
	}
	return ""
}
func summary(s string, n int) string {
	value := strings.Join(strings.Fields(s), " ")
	if len(value) <= n {
		return value
	}
	return strings.ToValidUTF8(value[:n], "") + "…"
}

func (s *server) catalog(ctx context.Context, q readQuery) catalogResult {
	items, bad := readOnline(ctx, s, q.Profile, func(ctx context.Context, k *kube) ([]catalogItem, *problem) {
		endpoint, ns, bad := q.target(k, false)
		if bad != nil {
			return nil, bad
		}
		route := readRoutes[q.Resource]
		kind := route.kind
		rows := make([]catalogItem, 0)
		seen := map[string]bool{}
		bad = readPages(ctx, k, endpoint, kind+"List", kind, q.Resource, func(obj catalogObject) *problem {
			m := obj.Metadata
			if q.Resource == "podmetrics" {
				// Metrics snapshots have no stable API UID. They never open a document.
				m.UID = m.Namespace + "/" + m.Name
				obj.Metadata.UID = m.UID
			}
			if m.UID == "" || seen[m.UID] || (q.Resource != "podmetrics" && len(m.UID) > 128) ||
				!route.validNamespace(m.Namespace, ns) || !route.validName(m.Name) {
				return blocked("api", "资源列表身份或命名空间异常，请刷新。")
			}
			seen[m.UID] = true
			rows = append(rows, obj.item(q.Resource))
			return nil
		})
		if bad != nil {
			if q.Resource == "podmetrics" {
				switch bad.stage {
				case "rbac":
					return nil, blocked("rbac", "当前身份缺少 Pod 指标读取权限（403，list pods.metrics.k8s.io）。")
				case "api":
					return nil, transient("metrics", "无法读取 Pod 指标，请检查 metrics.k8s.io API、metrics-server 和网络连接。")
				}
			}
			return nil, bad
		}
		sort.Slice(rows, func(i, j int) bool {
			a, b := rows[i], rows[j]
			if q.Resource == "events" && a.Created != b.Created {
				return a.Created > b.Created
			}
			if a.Name != b.Name {
				return a.Name < b.Name
			}
			return a.Namespace < b.Namespace
		})
		return rows, nil
	})
	if bad != nil {
		return catalogResult{Items: []catalogItem{}, Stage: bad.stage, Error: bad.message}
	}
	return catalogResult{Items: items}
}
