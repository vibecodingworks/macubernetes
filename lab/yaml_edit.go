package main

import (
	"bytes"
	"encoding/json"
	"maps"
	"slices"
	"strings"

	"k8s.io/apimachinery/pkg/api/resource"
	"k8s.io/apimachinery/pkg/util/validation"
)

// Initial sample object versions are 100 and 101. Keep the synthetic status
// clock independent from the conditional-write version of each sample.
const firstWriteVersion = 101

func podKey(id string, i int) string { return id + "/pods/" + podName(id, i) }

func (s *workloadStore) cursor() int {
	s.mu.Lock()
	defer s.mu.Unlock()
	return firstWriteVersion + s.revision
}

// At most one pending entry per edited sample, even for a long-lived watch.
// A slow watcher receives the most recent value for each changed Pod.
func (s *workloadStore) updatedPods(id string, after int) (int, []int) {
	s.mu.Lock()
	defer s.mu.Unlock()
	latest := firstWriteVersion + s.revision
	var changed []int
	if latest != after {
		for i, v := range s.podWrites[id] {
			if v > after {
				changed = append(changed, i)
			}
		}
		slices.SortFunc(changed, func(i, j int) int { return s.podWrites[id][i] - s.podWrites[id][j] })
	}
	return latest, changed
}

func (r catalogKind) editable() bool {
	switch r.kind {
	case "Pod", "Service", "Ingress", "ReplicaSet", "Job", "CronJob", "PersistentVolumeClaim", "ConfigMap":
		return true
	}
	return false
}

func (l *lab) editTarget(id, path string) (catalogKind, int, bool) {
	if rest, ok := strings.CutPrefix(path, "/api/v1/namespaces/"); ok {
		parts := strings.Split(rest, "/")
		if len(parts) == 3 && parts[1] == "pods" {
			for i := 0; i < l.n; i++ {
				if podNamespace(i) == parts[0] && podName(id, i) == parts[2] {
					return catalogKind{version: "v1", kind: "Pod", resource: "pods"}, i, true
				}
			}
		}
	}
	for _, r := range allKinds {
		if !r.editable() {
			continue
		}
		tail, ok := strings.CutPrefix(path, apiBase(r.version)+"/namespaces/")
		parts := strings.Split(tail, "/")
		if !ok || len(parts) != 3 || parts[1] != r.resource {
			continue
		}
		for _, i := range r.apps {
			if podNamespace(i) == parts[0] && l.sampleResource(id, r, i)["metadata"].(obj)["name"] == parts[2] {
				return r, i, true
			}
		}
	}
	return catalogKind{}, 0, false
}

func keysWithin(m obj, allowed ...string) bool {
	for k := range m {
		if !slices.Contains(allowed, k) {
			return false
		}
	}
	return true
}

// JSON merge-patch replaces complete arrays. Requiring every non-image
// field from the installed object prevents loss of hidden env and ports.
func patchedContainers(prior []obj, raw any) ([]obj, bool) {
	var submitted []obj
	data, err := json.Marshal(raw)
	if err != nil || json.Unmarshal(data, &submitted) != nil || len(submitted) != len(prior) {
		return nil, false
	}
	result := make([]obj, len(prior))
	for i, c := range submitted {
		image, ok := c["image"].(string)
		if !ok || image == "" || strings.ContainsAny(image, " \t\n\r") {
			return nil, false
		}
		expected := maps.Clone(prior[i])
		expected["image"] = image
		before, _ := json.Marshal(expected)
		after, _ := json.Marshal(c)
		if !bytes.Equal(before, after) {
			return nil, false
		}
		result[i] = expected
	}
	return result, true
}

// Model the supported sample fields and a few server-side invariants. This
// is intentionally not a replacement for Kubernetes admission or controllers.
func editSample(r catalogKind, current, patch obj) (obj, bool) {
	meta, _ := patch["metadata"].(obj)
	if !keysWithin(meta, "uid", "resourceVersion", "labels") {
		return nil, false
	}
	if raw, found := meta["labels"]; found && raw != nil {
		labels, ok := raw.(obj)
		if !ok {
			return nil, false
		}
		for k, v := range labels {
			if len(validation.IsQualifiedName(k)) != 0 {
				return nil, false
			}
			if v != nil {
				value, ok := v.(string)
				if !ok || len(validation.IsValidLabelValue(value)) != 0 {
					return nil, false
				}
			}
		}
	}
	if r.kind == "ConfigMap" {
		if !keysWithin(patch, "metadata", "data") {
			return nil, false
		}
		if raw, found := patch["data"]; found {
			change, ok := raw.(obj)
			if !ok || current["immutable"] == true {
				return nil, false
			}
			binary, _ := current["binaryData"].(obj)
			for key, value := range change {
				if len(validation.IsConfigMapKey(key)) != 0 || key == "lab-token" || hasField(binary, key) {
					return nil, false
				}
				if _, ok := value.(string); value != nil && !ok {
					return nil, false
				}
			}
		}
		return mergeFields(current, patch), true
	}
	if !keysWithin(patch, "metadata", "spec") {
		return nil, false
	}
	next := mergeFields(current, patch)
	if !hasField(patch, "spec") {
		return next, true
	}
	changes, ok := patch["spec"].(obj)
	if !ok {
		return nil, false
	}
	old := current["spec"].(obj)
	spec := next["spec"].(obj)
	switch r.kind {
	case "Pod":
		if !keysWithin(changes, "containers") {
			return nil, false
		}
		if value, found := changes["containers"]; found {
			containers, valid := patchedContainers(old["containers"].([]obj), value)
			if !valid {
				return nil, false
			}
			spec["containers"] = containers
		}
	case "Service":
		if hasField(changes, "clusterIP") || hasField(changes, "clusterIPs") {
			return nil, false
		}
		if raw, found := changes["ports"]; found {
			ports, ok := raw.([]any)
			if !ok || len(ports) == 0 {
				return nil, false
			}
			for _, entry := range ports {
				port, _ := entry.(obj)
				value, ok := port["port"].(float64)
				if !ok || value < 1 || value > 65535 || float64(int(value)) != value {
					return nil, false
				}
				switch target := port["targetPort"].(type) {
				case nil:
				case float64:
					if target < 1 || target > 65535 || float64(int(target)) != target {
						return nil, false
					}
				case string:
					if len(validation.IsValidPortName(target)) != 0 {
						return nil, false
					}
				default:
					return nil, false
				}
			}
		}
	case "Ingress":
		if raw, found := changes["rules"]; found {
			rules, ok := raw.([]any)
			if !ok || len(rules) == 0 {
				return nil, false
			}
			for _, entry := range rules {
				rule, ok := entry.(obj)
				if !ok || rule["http"] == nil {
					return nil, false
				}
			}
		}
	case "ReplicaSet", "Job":
		if hasField(changes, "selector") || (r.kind == "Job" && hasField(changes, "template")) {
			return nil, false
		}
		for _, field := range []string{"replicas", "parallelism", "completions", "backoffLimit"} {
			if v, found := changes[field]; found {
				n, ok := v.(float64)
				if !ok || n < 0 || n > 100000 || float64(int(n)) != n {
					return nil, false
				}
			}
		}
	case "CronJob":
		schedule, _ := spec["schedule"].(string)
		if !strings.HasPrefix(schedule, "@") && len(strings.Fields(schedule)) != 5 {
			return nil, false
		}
		if raw, found := changes["suspend"]; found {
			if _, ok := raw.(bool); !ok {
				return nil, false
			}
		}
	case "PersistentVolumeClaim":
		storage := func(m obj) (resource.Quantity, error) {
			resources, _ := m["resources"].(obj)
			requests, _ := resources["requests"].(obj)
			value, _ := requests["storage"].(string)
			return resource.ParseQuantity(value)
		}
		before, _ := storage(old)
		after, err := storage(spec)
		if !keysWithin(changes, "resources") || err != nil || after.Cmp(before) < 0 {
			return nil, false
		}
	}
	return next, true
}
