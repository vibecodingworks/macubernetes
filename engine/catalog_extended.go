package main

import (
	"fmt"
	"math"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"

	"k8s.io/apimachinery/pkg/api/resource"
	"k8s.io/apimachinery/pkg/util/validation"
)

func (r readRoute) clusterScoped() bool {
	switch r.kind {
	case "PersistentVolume", "StorageClass", "ClusterRole", "ClusterRoleBinding", "CustomResourceDefinition":
		return true
	}
	return false
}

func (r readRoute) validNamespace(name, scope string) bool {
	if r.clusterScoped() {
		return name == "" && scope == ""
	}
	return len(validation.IsDNS1123Label(name)) == 0 && (scope == "" || name == scope)
}

// Built-in RBAC names commonly contain colons. Restrict them to a single
// unambiguous URL path segment, including when received from the API.
var rbacName = regexp.MustCompile(`^[A-Za-z0-9_][A-Za-z0-9_.:@-]{0,252}$`)

func (r readRoute) validName(name string) bool {
	switch r.kind {
	case "Role", "ClusterRole", "RoleBinding", "ClusterRoleBinding":
		return rbacName.MatchString(name)
	}
	return len(validation.IsDNS1123Subdomain(name)) == 0
}

// A ConfigMap may contain credentials in any field. Keep only its key names.
type discardedValue struct{}

func (*discardedValue) UnmarshalJSON([]byte) error { return nil }

type catalogFields struct {
	Data, BinaryData                              map[string]discardedValue
	Immutable                                     bool
	Provisioner, ReclaimPolicy, VolumeBindingMode string
	RoleRef                                       struct{ Kind, Name string }
	Subjects                                      []struct{ Kind string }
	Rules                                         []struct{ Verbs, Resources []string }
	Timestamp                                     time.Time
	Window                                        string
	Containers                                    []struct{ Usage map[string]string }
}

type catalogStorageSpec struct {
	StorageClassName, VolumeName, PersistentVolumeReclaimPolicy string
	Resources                                                   struct{ Requests map[string]string }
	Capacity                                                    map[string]string
	AccessModes                                                 []string
	ClaimRef                                                    struct{ Name, Namespace string }
	Group, Scope                                                string
	Names                                                       struct{ Kind string }
	Versions                                                    []struct {
		Name   string
		Served bool
	}
}

func (c catalogObject) describe(kind string, row *catalogItem) {
	spec := c.Spec
	switch kind {
	case "configmaps":
		row.Status = "Mutable"
		if c.Immutable {
			row.Status = "Immutable"
		}
		keys := make([]string, 0, len(c.Data)+len(c.BinaryData))
		for key := range c.Data {
			keys = append(keys, key)
		}
		for key := range c.BinaryData {
			keys = append(keys, key)
		}
		sort.Strings(keys)
		row.Ready = strconv.Itoa(len(keys))
		row.Detail = strings.Join(keys, ", ")
	case "persistentvolumeclaims", "persistentvolumes":
		row.Status = c.Status.Phase
		row.Ready = firstText(c.Status.Capacity["storage"], spec.Capacity["storage"], spec.Resources.Requests["storage"])
		ref := spec.VolumeName
		if kind == "persistentvolumes" {
			ref = strings.Trim(spec.ClaimRef.Namespace+"/"+spec.ClaimRef.Name, "/")
		}
		row.Detail = joined(spec.StorageClassName, strings.Join(spec.AccessModes, ", "), ref, spec.PersistentVolumeReclaimPolicy)
	case "storageclasses":
		row.Status = firstText(c.ReclaimPolicy, "Delete")
		row.Ready = firstText(c.VolumeBindingMode, "Immediate")
		row.Detail = c.Provisioner
	case "roles", "clusterroles":
		verbs := make(map[string]bool)
		resources := make(map[string]bool)
		for _, rule := range c.Rules {
			for _, verb := range rule.Verbs {
				verbs[verb] = true
			}
			for _, name := range rule.Resources {
				resources[name] = true
			}
		}
		row.Status = strconv.Itoa(len(c.Rules))
		row.Ready = sortedNames(verbs)
		row.Detail = sortedNames(resources)
	case "rolebindings", "clusterrolebindings":
		row.Status = c.RoleRef.Kind
		row.Ready = strconv.Itoa(len(c.Subjects))
		row.Detail = c.RoleRef.Name
	case "customresourcedefinitions":
		row.Status = "Pending"
		if c.condition("Established", "True") {
			row.Status = "Established"
		}
		row.Ready = spec.Scope
		versions := []string{}
		for _, v := range spec.Versions {
			if v.Served {
				versions = append(versions, v.Name)
			}
		}
		row.Detail = joined(spec.Names.Kind, spec.Group, strings.Join(versions, ", "))
	}
}

func joined(parts ...string) string {
	var nonempty []string
	for _, part := range parts {
		if part != "" {
			nonempty = append(nonempty, part)
		}
	}
	return strings.Join(nonempty, " · ")
}
func sortedNames(names map[string]bool) string {
	result := make([]string, 0, len(names))
	for name := range names {
		result = append(result, name)
	}
	sort.Strings(result)
	return strings.Join(result, ", ")
}

func (c catalogObject) metricsRow(row catalogItem) catalogItem {
	// Metrics timestamps describe a usage sample, not the age of the Pod.
	row.Created = 0
	if !c.Timestamp.IsZero() {
		row.Created = c.Timestamp.Unix()
	}
	row.CPUMillis = c.usage("cpu", 1000)
	row.MemoryMiB = c.usage("memory", 1.0/(1<<20))
	row.Status = formatUsage(row.CPUMillis, "m")
	row.Ready = formatUsage(row.MemoryMiB, " MiB")
	row.Detail = joined(c.Window, fmt.Sprintf("%d 个容器", len(c.Containers)))
	return row
}

// Kubernetes quantities span cores, millicores, nanocores and binary memory
// units. Sum before rounding, and don't display partial usage as a Pod total.
func (c catalogObject) usage(key string, scale float64) *float64 {
	if len(c.Containers) == 0 {
		return nil
	}
	var total float64
	for _, container := range c.Containers {
		raw := container.Usage[key]
		if len(raw) > 64 {
			return nil
		}
		q, err := resource.ParseQuantity(raw)
		if err != nil || q.Sign() < 0 {
			return nil
		}
		total += q.AsApproximateFloat64() * scale
	}
	if math.IsNaN(total) || math.IsInf(total, 0) || total > 1e15 {
		return nil
	}
	return &total
}

func formatUsage(value *float64, unit string) string {
	if value == nil {
		return ""
	}
	if *value > 0 && *value < 0.1 {
		return "<0.1" + unit
	}
	return strconv.FormatFloat(math.Round(*value*10)/10, 'f', -1, 64) + unit
}
