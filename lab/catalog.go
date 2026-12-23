package main

import (
	"fmt"
	"net/http"
	"strconv"
	"strings"
	"time"
)

// Indices select the same app and namespace as the corresponding sample Pod.
type catalogKind struct {
	version, kind, resource string
	apps                    []int
}

var catalogKinds = []catalogKind{
	{"apps/v1", "Deployment", "deployments", []int{0, 1, 2, 4, 10, 11, 12, 14, 18}},
	{"apps/v1", "StatefulSet", "statefulsets", []int{3, 5, 6, 12, 19}},
	{"apps/v1", "DaemonSet", "daemonsets", []int{4, 8, 15, 16}},
	{"apps/v1", "ReplicaSet", "replicasets", []int{0, 1, 2, 4, 10, 11, 12, 14, 18}},
	{"batch/v1", "Job", "jobs", []int{7, 9, 17}},
	{"batch/v1", "CronJob", "cronjobs", []int{7, 9, 17}},
	{"networking.k8s.io/v1", "Ingress", "ingresses", []int{0, 2, 10, 11, 12, 18}},
	{"v1", "Service", "services", []int{0, 1, 2, 3, 5, 6, 10, 11, 12, 13, 18, 19}},
	{"v1", "Event", "events", []int{0, 2, 7, 8, 10, 13, 14, 16, 17, 18}},
}

func apiBase(version string) string {
	if version == "v1" {
		return "/api/v1"
	}
	return "/apis/" + version
}

// Return the group-version discovery documents for the simulated APIs only.
func discovery(path string) obj {
	if path == "/apis" {
		groups := []obj{}
		seen := map[string]bool{}
		for _, r := range allKinds {
			group, version, ok := strings.Cut(r.version, "/")
			if !ok || seen[group] {
				continue
			}
			seen[group] = true
			v := obj{"groupVersion": r.version, "version": version}
			groups = append(groups, obj{"name": group, "versions": []obj{v}, "preferredVersion": v})
		}
		return obj{"apiVersion": "v1", "kind": "APIGroupList", "groups": groups}
	}
	version := ""
	var resources []obj
	if path == "/api/v1" {
		resources = []obj{
			{"name": "pods", "kind": "Pod", "namespaced": true, "verbs": []string{"get", "list", "watch", "patch"}},
			{"name": "nodes", "kind": "Node", "namespaced": false, "verbs": []string{"get", "list"}},
			{"name": "namespaces", "kind": "Namespace", "namespaced": false, "verbs": []string{"get", "list"}},
			{"name": "secrets", "kind": "Secret", "namespaced": true, "verbs": []string{"get", "list", "create", "patch", "delete"}},
			{"name": "pods/log", "kind": "Pod", "namespaced": true, "verbs": []string{"get"}},
		}
	}
	for _, r := range allKinds {
		if path != apiBase(r.version) {
			continue
		}
		version = r.version
		verbs := []string{"get", "list"}
		if r.mutable() {
			verbs = append(verbs, "patch", "delete")
		} else if r.editable() {
			verbs = append(verbs, "patch")
		}
		if r.kind == "PodMetrics" {
			verbs = []string{"list"}
		}
		resources = append(resources, obj{"name": r.resource, "kind": r.kind, "namespaced": !r.clusterScoped(), "verbs": verbs})
	}
	if version == "" {
		return nil
	}
	return obj{"apiVersion": "v1", "kind": "APIResourceList", "groupVersion": version, "resources": resources}
}

// Accept only exact, read-only Kubernetes API paths. A name is only meaningful
// in a namespace, and the same names in the two clusters have distinct UIDs.
func (l *lab) catalog(id, path string, watch bool, send func(any), status func(int, string)) bool {
	for _, r := range allKinds {
		tail, ok := strings.CutPrefix(path, apiBase(r.version)+"/")
		if !ok {
			continue
		}
		parts := strings.Split(tail, "/")
		ns, name := "", ""
		switch {
		case len(parts) == 1 && parts[0] == r.resource:
		case len(parts) == 2 && r.clusterScoped() && parts[0] == r.resource:
			name = parts[1]
		case !r.clusterScoped() && (len(parts) == 3 || len(parts) == 4) && parts[0] == "namespaces" && parts[1] != "" && parts[2] == r.resource:
			ns = parts[1]
			if len(parts) == 4 {
				name = parts[3]
			}
		default:
			continue
		}
		if watch {
			status(http.StatusMethodNotAllowed, "MethodNotAllowed")
			return true
		}
		mode := l.modeFor(id)
		if r.kind == "PodMetrics" {
			switch {
			case name != "":
				status(404, "NotFound")
				return true
			case mode == "metrics-unavailable":
				status(503, "ServiceUnavailable")
				return true
			case mode == "metrics-forbidden":
				status(403, "Forbidden")
				return true
			}
		}
		if mode == "document-unauthorized" && name != "" {
			status(http.StatusUnauthorized, "Unauthorized")
			return true
		}
		scopedDeployment := mode == "catalog-deployment-scoped-list" && r.kind == "Deployment" &&
			name == "" && (ns == "" || ns == "platform")
		if scopedDeployment || (mode == "catalog-forbidden" && name == "") || (mode == "document-forbidden" && name != "") {
			status(http.StatusForbidden, "Forbidden")
			return true
		}
		items := []obj{}
		count := len(r.apps)
		if r.kind == "PodMetrics" {
			count = l.n
		}
		for index := 0; index < count; index++ {
			i := index
			if r.kind != "PodMetrics" {
				i = r.apps[index]
			}
			if ns != "" && podNamespace(i) != ns {
				continue
			}
			item := l.currentSample(id, r, i)
			if item == nil {
				continue
			}
			if name == "" {
				items = append(items, item)
				continue
			}
			if item["metadata"].(obj)["name"] == name {
				if r.kind == "CustomResourceDefinition" && mode == "custom-crd-replaced" {
					item = mergeFields(item, obj{"metadata": obj{"uid": "replacement-" + name}})
				}
				if (r.mutable() || r.editable()) && mode == "write-stale" {
					item = mergeFields(item, obj{"metadata": obj{"resourceVersion": "999999"}})
				}
				send(item)
				return true
			}
		}
		if name != "" {
			status(http.StatusNotFound, "NotFound")
			return true
		}
		send(obj{"kind": r.kind + "List", "apiVersion": r.version, "metadata": obj{"resourceVersion": "100"}, "items": items})
		return true
	}
	return false
}

func (l *lab) sampleResource(id string, r catalogKind, i int) obj {
	switch r.kind {
	case "Deployment", "ReplicaSet", "StatefulSet", "DaemonSet", "CronJob", "Job", "Service", "Ingress", "Event":
	default:
		return l.platformResource(id, r, i)
	}
	app, ns := apps[i], podNamespace(i)
	name := app
	if r.kind == "ReplicaSet" {
		name += fmt.Sprintf("-%08x", 0x746faa30+31*i)
	}
	if r.kind == "Job" {
		name += "-29865420"
	}
	if r.kind == "Event" {
		name += fmt.Sprintf(".%016x", 0x18fc2000+31*i)
	}
	created := l.start.Add(-time.Duration(i*81+28) * time.Minute)
	labels := obj{"app": app}
	meta := obj{"name": name, "namespace": ns, "uid": id + "-" + r.resource + "-" + name, "resourceVersion": "100", "creationTimestamp": created.Format(time.RFC3339), "labels": labels}
	item := obj{"kind": r.kind, "apiVersion": r.version, "metadata": meta}
	container := obj{"name": app, "image": podImage(app, i)}
	if r.kind == "Deployment" && i == 0 {
		container["env"] = []obj{{"name": "DEPLOYMENT_PRIVATE_FIXTURE", "value": "synthetic-deployment-env-canary"}}
	}
	podSpec := obj{"containers": []obj{container}}
	template := obj{"metadata": obj{"labels": labels}, "spec": podSpec}
	selector := obj{"matchLabels": labels}
	switch r.kind {
	case "Deployment", "ReplicaSet", "StatefulSet":
		want, ready := 1+i%3, 1+i%3
		if i == 11 {
			ready--
		}
		spec := obj{"replicas": want, "selector": selector, "template": template}
		if r.kind == "StatefulSet" {
			spec["serviceName"] = app
			if app == "registry" {
				spec["updateStrategy"] = obj{"type": "OnDelete"}
			}
		}
		if r.kind == "Deployment" && app == "ingress" {
			meta["annotations"] = obj{"macubernetes.io/protect-delete": "true"}
		}
		item["spec"] = spec
		item["status"] = obj{"replicas": want, "readyReplicas": ready, "updatedReplicas": want, "availableReplicas": ready, "currentReplicas": want}
	case "DaemonSet":
		meta["annotations"] = obj{daemonGeneration: "1"}
		item["spec"] = obj{"selector": selector, "template": template}
		item["status"] = obj{"desiredNumberScheduled": 4, "currentNumberScheduled": 4, "numberReady": 4, "numberAvailable": 4, "updatedNumberScheduled": 4}
	case "CronJob", "Job":
		podSpec["restartPolicy"] = "Never"
		job := obj{"completions": 1, "backoffLimit": 2, "template": template}
		if r.kind == "CronJob" {
			item["spec"] = obj{"schedule": fmt.Sprintf("%d */4 * * *", i), "suspend": i == 17, "jobTemplate": obj{"spec": job}}
			item["status"] = obj{"lastScheduleTime": created.Add(time.Minute).Format(time.RFC3339), "active": []obj{}}
		} else {
			status := obj{"startTime": created.Add(time.Minute).Format(time.RFC3339)}
			switch i {
			case 7:
				status["active"] = 1
			case 17:
				status["failed"] = 3
				status["conditions"] = []obj{{"type": "Failed", "status": "True", "reason": "BackoffLimitExceeded"}}
			default:
				status["succeeded"] = 1
				status["completionTime"] = created.Add(2 * time.Minute).Format(time.RFC3339)
				status["conditions"] = []obj{{"type": "Complete", "status": "True"}}
			}
			item["spec"], item["status"] = job, status
		}
	case "Service":
		port := map[int]int{3: 6379, 5: 5432, 6: 5672, 13: 53, 19: 6379}[i]
		if port == 0 {
			port = 8080
		}
		kind := "ClusterIP"
		if i == 0 {
			kind = "LoadBalancer"
			item["status"] = obj{"loadBalancer": obj{"ingress": []obj{{"ip": "192.0.2.10"}}}}
		}
		item["spec"] = obj{"type": kind, "selector": labels, "clusterIP": networkPrefix(id) + ".100." + strconv.Itoa(i+10), "ports": []obj{{"name": "main", "protocol": "TCP", "port": port, "targetPort": port}}}
	case "Ingress":
		backend := obj{"service": obj{"name": app, "port": obj{"number": 8080}}}
		path := obj{"path": "/", "pathType": "Prefix", "backend": backend}
		rule := obj{"host": app + "." + id + ".example.invalid", "http": obj{"paths": []obj{path}}}
		item["spec"] = obj{"ingressClassName": "nginx", "rules": []obj{rule}}
		item["status"] = obj{"loadBalancer": obj{"ingress": []obj{{"ip": "192.0.2.10"}}}}
	case "Event":
		created = l.start.Add(-time.Duration(i*73+14) * time.Minute)
		meta["creationTimestamp"] = created.Format(time.RFC3339)
		pod := podName(id, i)
		reason, message, kind := "Started", "Started container "+app, "Normal"
		if i == 7 {
			reason, message, kind = "FailedMount", "Waiting for the report volume", "Warning"
		}
		if i == 17 {
			reason, message, kind = "BackOff", "Back-off restarting container audit-worker", "Warning"
		}
		item["involvedObject"] = obj{"apiVersion": "v1", "kind": "Pod", "namespace": ns, "name": pod, "uid": id + "-" + pod}
		item["source"] = obj{"component": "kubelet", "host": nodeName(id, i%4+1)}
		item["type"], item["message"], item["reason"], item["count"] = kind, message, reason, 1
		item["firstTimestamp"], item["lastTimestamp"] = created.Format(time.RFC3339), created.Add(time.Minute).Format(time.RFC3339)
	}
	return item
}
