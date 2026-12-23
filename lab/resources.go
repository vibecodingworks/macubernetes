package main

import (
	"fmt"
	"time"
)

func networkPrefix(id string) string {
	if id == "direct" {
		return "10.54"
	}
	return "10.32"
}

func nodeName(id string, n int) string { return fmt.Sprintf("%s-node-%02d", id, n) }

// Nodes and namespaces are independent of the current Pod list. A cordoned
// fifth worker and an empty sandbox exercise the zero-Pod cases in the UI.
func (l *lab) clusterResources(id, resource string) (string, []obj) {
	metadata := func(name string, age time.Duration, labels obj) obj {
		return obj{
			"name": name, "uid": id + "-" + name, "resourceVersion": "100",
			"creationTimestamp": l.start.Add(-age).Format(time.RFC3339), "labels": labels,
		}
	}
	if resource == "namespaces" {
		items := make([]obj, 0, len(namespaces))
		ages := map[string]time.Duration{"default": 45 * 24 * time.Hour, "platform": 32 * 24 * time.Hour, "system": 45 * 24 * time.Hour, "sandbox": 18 * time.Hour}
		for _, name := range namespaces {
			items = append(items, obj{
				"apiVersion": "v1", "kind": "Namespace",
				"metadata": metadata(name, ages[name], obj{"kubernetes.io/metadata.name": name}),
				"status":   obj{"phase": "Active"},
			})
		}
		return "Namespace", items
	}
	ages := []int{45, 33, 21, 12, 2}
	items := make([]obj, 0, len(ages))
	for i, days := range ages {
		n := i + 1
		name := nodeName(id, n)
		role := "worker"
		if n == 1 {
			role = "control-plane"
		}
		labels := obj{"kubernetes.io/hostname": name, "kubernetes.io/arch": "arm64", "kubernetes.io/os": "linux", "node-role.kubernetes.io/" + role: ""}
		items = append(items, obj{
			"apiVersion": "v1", "kind": "Node",
			"metadata": metadata(name, time.Duration(days)*24*time.Hour, labels),
			"spec":     obj{"unschedulable": n == 5},
			"status": obj{
				"conditions": []obj{{"type": "Ready", "status": "True", "reason": "KubeletReady"}},
				"addresses":  []obj{{"type": "Hostname", "address": name}, {"type": "InternalIP", "address": fmt.Sprintf("%s.0.%d", networkPrefix(id), 10+n)}},
				"nodeInfo":   obj{"kubeletVersion": "v1.34.2", "operatingSystem": "linux", "osImage": "Ubuntu 24.04.3 LTS", "architecture": "arm64"},
			},
		})
	}
	return "Node", items
}
