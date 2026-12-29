package main

import (
	"encoding/json"
	"fmt"
	"net/http"
	"os"
	"strconv"
	"strings"
	"time"
)

type obj = map[string]any

var apps = []string{
	"api-gateway", "auth-service", "web-frontend", "redis", "sync-worker", "postgres", "queue", "report-worker",
	"metrics-agent", "cert-issuer", "billing-api", "preview", "registry", "coredns", "event-router", "proxy",
	"tracing-agent", "audit-worker", "ingress", "cache",
}
var namespaces = []string{"default", "platform", "system", "sandbox"}

// List and watch simulate changing status independently of edit versions.
// GET and PATCH share the stored manifest's stable status for each version.
const podManifestRevision int64 = 100

func (l *lab) rev() int64       { return podManifestRevision + int64(time.Since(l.start)/(5*time.Second)) }
func podNamespace(i int) string { return namespaces[(i%len(apps))/8] }
func podImage(app string, i int) string {
	return "registry.example.invalid/team/" + app + ":1." + strconv.Itoa(i%8) + ".3"
}
func podName(id string, i int) string {
	suffix := fmt.Sprintf("%05x", 0x91d23+31*i)
	if id == "direct" {
		suffix = "e" + suffix[1:]
	}
	return apps[i%len(apps)] + "-" + suffix
}
func (l *lab) pod(id string, i int, rev int64) obj {
	l.workloads.mu.Lock()
	defer l.workloads.mu.Unlock()
	return l.podLocked(id, i, rev)
}

func (l *lab) podLocked(id string, i int, rev int64) obj {
	app, name, ns := apps[i%len(apps)], podName(id, i), podNamespace(i)
	created := l.start.Add(-time.Duration(i*73+15) * time.Minute)
	phase := "Running"
	ready := true
	restarts := []int{0, 0, 0, 1, 0, 0, 2, 0, 1, 0}[i%10]
	// One periodically changing Pod per cluster, easy to recognize in WATCH tests.
	if i == 0 {
		restarts = 1 + int((rev-podManifestRevision)%6)
	}
	img := podImage(app, i)
	addr := fmt.Sprintf("%s.%d.%d", networkPrefix(id), i/250+1, i%250+2)
	state := obj{"running": obj{"startedAt": created.Format(time.RFC3339)}}
	// Use absolute indices so large lists only contain one of each example.
	switch i {
	case 4: // sync-worker
		phase, ready = "Succeeded", false
		state = obj{"terminated": obj{"reason": "Completed", "exitCode": 0}}
	case 7: // report-worker
		phase, ready = "Pending", false
		state = obj{"waiting": obj{"reason": "ContainerCreating"}}
	case 10, 14: // billing-api failed readiness, event-router is shutting down
		ready = false
	case 11: // preview
		phase, ready = "Pending", false
		state = obj{"waiting": obj{"reason": "ImagePullBackOff"}}
	case 17: // audit-worker, matching its BackOff event
		ready, restarts = false, 8
		state = obj{"waiting": obj{"reason": "CrashLoopBackOff"}}
	case 19: // cache
		phase, ready = "Failed", false
		state = obj{"terminated": obj{"reason": "OOMKilled", "exitCode": 137}}
	}
	containers := []obj{{"name": app, "image": img, "ports": []obj{{"containerPort": 8080}}}}
	statuses := []obj{{"name": app, "image": img, "ready": ready, "restartCount": restarts, "state": state}}
	if i == 0 {
		// This harmless canary exercises the same redaction path as real env literals.
		containers[0]["env"] = []obj{{"name": "LAB_MARKER", "value": "synthetic-value-canary"}}
		proxyImage := "registry.example.invalid/team/proxy:2.9.0"
		containers = append(containers, obj{"name": "proxy", "image": proxyImage, "ports": []obj{{"containerPort": 15001}}})
		statuses = append(statuses, obj{"name": "proxy", "image": proxyImage, "ready": true, "restartCount": 1, "state": state})
	}
	item := obj{
		"apiVersion": "v1", "kind": "Pod",
		"metadata": obj{
			"uid": id + "-" + name, "resourceVersion": "100",
			"name": name, "namespace": ns, "creationTimestamp": created.Format(time.RFC3339),
			"labels": obj{"app": app, "environment": id, "team": "platform"},
		},
		"spec": obj{
			"nodeName":   nodeName(id, i%4+1),
			"containers": containers,
		},
		"status": obj{
			"phase": phase, "podIP": addr,
			"conditions":        []obj{{"type": "Ready", "status": map[bool]string{true: "True", false: "False"}[ready]}},
			"containerStatuses": statuses,
		},
	}
	if phase == "Succeeded" || phase == "Failed" {
		item["spec"].(obj)["restartPolicy"] = "Never"
	}
	if i == 14 {
		item["metadata"].(obj)["deletionTimestamp"] = l.start.Format(time.RFC3339)
	}
	// Only edits change the object's version. The synthetic restart clock
	// still drives WATCH and current status while a user is editing.
	if saved := l.workloads.rows[podKey(id, i)]; saved != nil {
		item["metadata"] = mergeFields(saved["metadata"].(obj), nil)
		item["spec"] = saved["spec"]
		for j, c := range saved["spec"].(obj)["containers"].([]obj) {
			statuses[j]["image"] = c["image"]
		}
	}
	return item
}

func (l *lab) api(id string, w http.ResponseWriter, r *http.Request) {
	path := strings.TrimSuffix(r.URL.Path, "/")
	watch := r.URL.Query().Get("watch") == "true" || r.URL.Query().Get("watch") == "1"
	if !strings.Contains(path, "/secrets") {
		l.log.Printf("%s %s watch=%t", id, path, watch)
	}
	mode := l.modeFor(id)
	if mode == "blackhole" {
		<-r.Context().Done()
		return
	}
	if mode == "api-down" {
		conn, _, err := w.(http.Hijacker).Hijack()
		if err == nil {
			conn.Close()
		}
		return
	}
	w.Header().Set("Content-Type", "application/json")
	send := func(v any) { json.NewEncoder(w).Encode(v) }
	status := func(code int, reason string) {
		w.WriteHeader(code)
		reply := obj{"apiVersion": "v1", "kind": "Status", "status": "Failure", "code": code, "reason": reason, "message": "Simulated " + reason}
		// Match Kubernetes object-level StatusDetails for delete verification.
		// Other route failures must not be treated as evidence of deletion.
		if code == http.StatusNotFound && r.Method == http.MethodGet {
			p := strings.Split(strings.Trim(path, "/"), "/")
			switch {
			case len(p) == 6 && p[0] == "api" && p[1] == "v1" && p[2] == "namespaces" && p[4] == "secrets":
				reply["reason"] = "NotFound"
				reply["details"] = obj{"name": p[5], "kind": "secrets"}
			case len(p) == 7 && p[0] == "apis" && p[1] == "apps" && p[2] == "v1" && p[3] == "namespaces":
				if _, _, ok := labTarget(path); ok {
					reply["reason"] = "NotFound"
					reply["details"] = obj{"name": p[6], "kind": p[5], "group": "apps"}
				}
			}
		}
		send(reply)
	}
	if id == "tunnel" && (r.TLS.ServerName != apiName || r.Host != apiName+":6443") {
		status(421, "WrongServerName")
		return
	}
	// Both synthetic credentials are valid so rotation tests cannot pass
	// simply because the server rejects the replacement identity.
	auth := r.Header.Get("Authorization")
	if mode == "unauthorized" || (auth != "Bearer synthetic-lab-token" && auth != "Bearer synthetic-lab-rotated") {
		status(401, "Unauthorized")
		return
	}
	if mode == "forbidden" && strings.Contains(path, "/pods") {
		status(403, "Forbidden")
		return
	}
	if l.nodeShellAPI(id, path, w, r, send, status) {
		return
	}
	if (r.Method == "POST" || r.Method == "GET") && (strings.HasSuffix(path, "/exec") || strings.HasSuffix(path, "/portforward")) {
		l.syntheticStreams(id, w, r, status)
		return
	}
	if l.secret(id, path, r, w, send, status) {
		return
	}
	if r.Method == "PATCH" || r.Method == "DELETE" {
		l.mutate(id, path, r, send, status)
		return
	}
	if r.Method != "GET" {
		status(405, "MethodNotAllowed")
		return
	}
	switch path {
	case "/version":
		send(obj{"major": "1", "minor": "34", "gitVersion": "v1.34.2", "gitCommit": "lab", "platform": "linux/arm64"})
		return
	case "/readyz", "/livez", "/healthz":
		w.Header().Set("Content-Type", "text/plain")
		fmt.Fprint(w, "ok")
		return
	case "/api":
		send(obj{"kind": "APIVersions", "versions": []string{"v1"}})
		return
	}
	if d := discovery(path); d != nil {
		send(d)
		return
	}
	if l.customResources(id, path, watch, send, status) {
		return
	}
	if l.catalog(id, path, watch, send, status) {
		return
	}
	parts := strings.Split(strings.Trim(path, "/"), "/")
	// A denial of cluster-level enumeration must not affect the namespaced
	// Pod list, the running watcher, or access to other resource kinds.
	if (len(parts) == 3 || len(parts) == 4) && parts[0] == "api" && parts[1] == "v1" && (parts[2] == "nodes" || parts[2] == "namespaces") {
		resource := parts[2]
		if mode == resource+"-forbidden" {
			status(http.StatusForbidden, "Forbidden")
			return
		}
		if watch {
			status(http.StatusMethodNotAllowed, "MethodNotAllowed")
			return
		}
		kind, items := l.clusterResources(id, resource)
		if len(parts) == 4 {
			for _, item := range items {
				if item["metadata"].(obj)["name"] == parts[3] {
					send(item)
					return
				}
			}
			status(http.StatusNotFound, "NotFound")
			return
		}
		send(obj{"kind": kind + "List", "apiVersion": "v1", "metadata": obj{"resourceVersion": "100"}, "items": items})
		return
	}
	ns := ""
	if len(parts) >= 5 && len(parts) <= 7 && parts[0] == "api" && parts[1] == "v1" && parts[2] == "namespaces" && parts[3] != "" && parts[4] == "pods" && (len(parts) < 7 || parts[6] == "log") {
		ns = parts[3]
	} else if path != "/api/v1/pods" {
		status(404, "NotFound")
		return
	}
	rev := l.rev()
	if watch {
		cursor := l.workloads.cursor()
		// Trigger one expired-version cycle. A new LIST followed by a watch works.
		if mode == "gone" {
			os.WriteFile(l.files.Mode, []byte("normal"), 0600)
			l.mode.CompareAndSwap("gone", "normal")
			status(410, "Expired")
			return
		}
		w.WriteHeader(200)
		w.(http.Flusher).Flush()
		timer := time.NewTicker(500 * time.Millisecond)
		defer timer.Stop()
		absent := mode == "logs-deleted"
		if requested, err := strconv.Atoi(r.URL.Query().Get("resourceVersion")); err == nil && requested > 0 && requested <= cursor {
			cursor = requested
		}
		emit := func(kind string, i int, tick int64) bool {
			if err := json.NewEncoder(w).Encode(obj{"type": kind, "object": l.pod(id, i, tick)}); err != nil {
				return false
			}
			w.(http.Flusher).Flush()
			return true
		}
		for {
			select {
			case <-r.Context().Done():
				return
			case <-timer.C:
				m := l.modeFor(id)
				if m == "blackhole" {
					continue
				}
				switch m {
				case "api-down", "target-down", "gone", "forbidden", "unauthorized", "ssh-down":
					return
				}
				next, changed := l.workloads.updatedPods(id, cursor)
				cursor = next
				for _, i := range changed {
					if (ns != "" && podNamespace(i) != ns) || (i == 0 && (absent || m == "logs-deleted")) {
						continue
					}
					if !emit("MODIFIED", i, l.rev()) {
						return
					}
				}
				if ns != "" && ns != "default" {
					continue
				}
				kind, cur := "MODIFIED", l.rev()
				switch {
				case !absent && m == "logs-deleted":
					kind, absent = "DELETED", true
				case absent && m != "logs-deleted":
					kind, absent = "ADDED", false
				case absent || cur <= rev:
					continue
				}
				rev = max(cur, rev+1)
				if !emit(kind, 0, rev) {
					return
				}
			}
		}
	}
	if len(parts) >= 6 {
		for i := 0; i < l.n; i++ {
			if (i == 0 && mode == "logs-deleted") || podNamespace(i) != ns || podName(id, i) != parts[5] {
				continue
			}
			if len(parts) == 7 {
				l.podLog(id, l.pod(id, i, rev), w, r, status)
			} else if mode == "document-unauthorized" {
				status(http.StatusUnauthorized, "Unauthorized")
			} else if mode == "document-forbidden" {
				status(http.StatusForbidden, "Forbidden")
			} else {
				pod := l.pod(id, i, podManifestRevision)
				meta := pod["metadata"].(obj)
				if mode == "write-stale" {
					meta["resourceVersion"] = "999999"
				}
				if mode == "replaced-before-stream" || (mode == "replaced-during-log" && l.replaced.Load() == meta["uid"]) ||
					(mode == "replaced-during-stream" && l.replaced.Load() == meta["name"]) {
					meta["uid"] = meta["uid"].(string) + "-replacement"
				}
				send(pod)
			}
			return
		}
		status(http.StatusNotFound, "NotFound")
		return
	}
	// Honour the health probe's limit=1 without building a 10,000-row list.
	// Pin the synthetic status clock while paging. If an edit changed the
	// fixture, expire the cursor rather than combining two snapshots.
	q := r.URL.Query()
	limit, err := strconv.Atoi(q.Get("limit"))
	if q.Has("limit") && (err != nil || limit < 0) {
		status(http.StatusBadRequest, "Invalid")
		return
	}
	start := 0
	cursor := l.podPageVersion(id, ns)
	prefix := fmt.Sprintf("%s:%s:%d:%t:", id, ns, cursor, mode == "logs-deleted")
	if token := q.Get("continue"); token != "" {
		tail, ok := strings.CutPrefix(token, prefix)
		var tick int64
		if n, err := fmt.Sscanf(tail, "%d:%d", &tick, &start); !ok || err != nil || n != 2 ||
			tick < 100 || tick > rev || start <= 0 || start >= l.n || tail != fmt.Sprintf("%d:%d", tick, start) {
			status(http.StatusGone, "Expired")
			return
		}
		rev = tick
	}
	metadata := obj{"resourceVersion": strconv.Itoa(cursor)}
	items := []obj{}
	for i := start; i < l.n; i++ {
		if (i == 0 && mode == "logs-deleted") || (ns != "" && podNamespace(i) != ns) {
			continue
		}
		if limit > 0 && len(items) == limit {
			metadata["continue"] = fmt.Sprintf("%s%d:%d", prefix, rev, i)
			break
		}
		items = append(items, l.pod(id, i, rev))
	}
	if cursor != l.podPageVersion(id, ns) {
		status(http.StatusGone, "Expired")
		return
	}
	send(obj{"kind": "PodList", "apiVersion": "v1", "metadata": metadata, "items": items})
}

// An edit in a different cluster or namespace cannot invalidate this page.
func (l *lab) podPageVersion(id, ns string) int {
	l.workloads.mu.Lock()
	defer l.workloads.mu.Unlock()
	cursor := firstWriteVersion
	for i, v := range l.workloads.podWrites[id] {
		if ns == "" || podNamespace(i) == ns {
			cursor = max(cursor, v)
		}
	}
	return cursor
}
