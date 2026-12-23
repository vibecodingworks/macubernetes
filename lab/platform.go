package main

import (
	"fmt"
	"time"
)

const rbacVersion = "rbac.authorization.k8s.io/v1"

// The metric indices are generated from actual fixture Pods. Other objects
// use fixed application indices, matching the namespace convention in api.go.
var platformKinds = []catalogKind{
	{"v1", "ConfigMap", "configmaps", []int{0, 2, 10, 13, 18}},
	{"v1", "PersistentVolumeClaim", "persistentvolumeclaims", []int{3, 5, 12, 19}},
	{"v1", "PersistentVolume", "persistentvolumes", []int{3, 5, 12, 19}},
	{"storage.k8s.io/v1", "StorageClass", "storageclasses", []int{0, 1}},
	{rbacVersion, "Role", "roles", []int{0, 10, 16}},
	{rbacVersion, "RoleBinding", "rolebindings", []int{0, 10, 16}},
	{rbacVersion, "ClusterRole", "clusterroles", []int{0, 1}},
	{rbacVersion, "ClusterRoleBinding", "clusterrolebindings", []int{0, 1}},
	{"apiextensions.k8s.io/v1", "CustomResourceDefinition", "customresourcedefinitions", []int{0, 1}},
	{"metrics.k8s.io/v1beta1", "PodMetrics", "pods", nil},
}

var allKinds = append(append([]catalogKind(nil), catalogKinds...), platformKinds...)

func (r catalogKind) clusterScoped() bool {
	switch r.kind {
	case "PersistentVolume", "StorageClass", "ClusterRole", "ClusterRoleBinding", "CustomResourceDefinition":
		return true
	}
	return false
}

func (r catalogKind) commandName() string {
	if r.kind == "PodMetrics" {
		return "podmetrics"
	}
	return r.resource
}

const (
	configCanary     = "synthetic-data-canary"
	annotationCanary = "synthetic-annotation-canary"
	binaryCanary     = "c3ludGhldGljLWJpbmFyeS1jYW5hcnk="
)

func (l *lab) platformResource(id string, r catalogKind, i int) obj {
	app, ns := apps[i%len(apps)], podNamespace(i)
	name := app
	meta := obj{"resourceVersion": "101", "creationTimestamp": l.start.Add(-time.Duration(i+2) * 24 * time.Hour).Format(time.RFC3339)}
	if !r.clusterScoped() {
		meta["namespace"] = ns
	}
	item := obj{"kind": r.kind, "apiVersion": r.version, "metadata": meta}
	switch r.kind {
	case "PodMetrics":
		// No UID is assigned by the metrics API. Include every container and
		// alternate supported quantity units to exercise CPU and memory sums.
		containers := []obj{{"name": app, "usage": obj{"cpu": fmt.Sprintf("%dm", 50+i%220), "memory": fmt.Sprintf("%dMi", 64+i%512)}}}
		if i == 0 {
			containers = append(containers, obj{"name": "proxy", "usage": obj{"cpu": "25000000n", "memory": "32768Ki"}})
		}
		if i == 1 {
			// A second digit boundary distinguishes numeric sorting from display-text sorting.
			containers[0]["usage"] = obj{"cpu": "125m", "memory": "1Gi"}
		}
		item["metadata"] = obj{"name": podName(id, i), "namespace": ns}
		item["timestamp"] = time.Now().UTC().Truncate(15 * time.Second).Format(time.RFC3339)
		item["window"] = "15s"
		item["containers"] = containers
		return item
	case "ConfigMap":
		name = app + "-settings"
		meta["annotations"] = obj{"lab.example.invalid/marker": annotationCanary}
		item["data"] = obj{"region": "local", "environment": id, "lab-token": configCanary}
		item["binaryData"] = obj{"sample.bin": binaryCanary}
	case "PersistentVolumeClaim", "PersistentVolume":
		claim, volume := app+"-data", "lab-volume-"+app
		size := fmt.Sprintf("%dGi", 8*(1+i%4))
		modes := []string{"ReadWriteOnce"}
		class := "lab-fast"
		if i == 12 {
			class = "lab-archive"
		}
		spec := obj{"accessModes": modes, "storageClassName": class, "volumeMode": "Filesystem"}
		state := obj{"phase": "Bound"}
		if r.kind == "PersistentVolumeClaim" {
			name = claim
			spec["volumeName"] = volume
			spec["resources"] = obj{"requests": obj{"storage": size}}
			state["capacity"] = obj{"storage": size}
			state["accessModes"] = modes
		} else {
			name = volume
			spec["capacity"] = obj{"storage": size}
			spec["persistentVolumeReclaimPolicy"] = "Retain"
			spec["claimRef"] = obj{"namespace": ns, "name": claim}
			spec["csi"] = obj{"driver": "storage.example.invalid", "volumeHandle": volume}
		}
		item["spec"], item["status"] = spec, state
	case "StorageClass":
		name = []string{"lab-fast", "lab-archive"}[i]
		item["provisioner"] = "storage.example.invalid"
		item["reclaimPolicy"] = "Retain"
		item["allowVolumeExpansion"] = true
		item["volumeBindingMode"] = "WaitForFirstConsumer"
	case "Role", "RoleBinding", "ClusterRole", "ClusterRoleBinding":
		name = "lab:observe:" + app
		if r.kind == "Role" || r.kind == "ClusterRole" {
			item["rules"] = []obj{{"apiGroups": []string{""}, "resources": []string{"pods", "services"}, "verbs": []string{"get", "list", "watch"}}}
		} else {
			role := "Role"
			if r.kind == "ClusterRoleBinding" {
				role = "ClusterRole"
			}
			item["roleRef"] = obj{"apiGroup": "rbac.authorization.k8s.io", "kind": role, "name": name}
			item["subjects"] = []obj{{"kind": "ServiceAccount", "namespace": ns, "name": "synthetic-lab-reader"}}
		}
	case "CustomResourceDefinition":
		group := "lab.example.invalid"
		singular := []string{"widget", "report"}[i]
		plural := singular + "s"
		name = plural + "." + group
		schema := obj{"openAPIV3Schema": obj{"type": "object", "properties": obj{"spec": obj{"type": "object"}}}}
		names := obj{"kind": []string{"Widget", "Report"}[i], "plural": plural, "singular": singular}
		item["spec"] = obj{
			"group": group, "scope": []string{"Namespaced", "Cluster"}[i], "names": names,
			"versions": []obj{{"name": "v1", "served": true, "storage": true, "schema": schema}},
		}
		item["status"] = obj{"conditions": []obj{{"type": "Established", "status": "True", "reason": "InitialNamesAccepted"}}}
	}
	meta["name"], meta["uid"] = name, id+"-"+r.resource+"-"+name
	return item
}
