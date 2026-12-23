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

// Only registered in lab builds with -tags streamtest.
var streamTest http.HandlerFunc

var apps = []string{
	"api-gateway", "auth-service", "web-frontend", "redis", "sync-worker", "postgres", "queue", "report-worker",
	"metrics-agent", "cert-issuer", "billing-api", "preview", "registry", "coredns", "event-router", "proxy",
	"tracing-agent", "audit-worker", "ingress", "cache",
}
var namespaces = []string{"default", "platform", "system", "sandbox"}

func (l *lab) rev() int64 { return 100 + int64(time.Since(l.start)/(5*time.Second)) }
func (l *lab) pod(id string, i int, rev int64) obj {
	ns := namespaces[(i%len(apps))/8]
	app := apps[i%len(apps)]
	suffix := fmt.Sprintf("%05x", 0x91d23+31*i)
	if id == "direct" {
		suffix = "e" + suffix[1:]
	}
	name := app + "-" + suffix
	created := l.start.Add(-time.Duration(i*73+15) * time.Minute)
	phase := "Running"
	ready := true
	restarts := []int{0, 0, 0, 1, 0, 0, 2, 0, 1, 0}[i%10]
	// One periodically changing Pod per cluster, easy to recognize in WATCH tests.
	if i == 0 {
		restarts = int((rev - 100) % 6)
	}
	if i == 7 {
		phase = "Pending"
		ready = false
	}
	img := "registry.example.invalid/team/" + app + ":1." + strconv.Itoa(i%8) + ".3"
	addr := fmt.Sprintf("%s.%d.%d", networkPrefix(id), i/250+1, i%250+2)
	state := obj{"running": obj{"startedAt": created.Format(time.RFC3339)}}
	if !ready {
		state = obj{"waiting": obj{"reason": "ContainerCreating"}}
	}
	return obj{
		"apiVersion": "v1", "kind": "Pod",
		"metadata": obj{
			"uid": id + "-" + name, "resourceVersion": strconv.FormatInt(rev, 10),
			"name": name, "namespace": ns, "creationTimestamp": created.Format(time.RFC3339),
			"labels": obj{"app": app, "environment": id, "team": "platform"},
		},
		"spec": obj{
			"nodeName":   nodeName(id, i%4+1),
			"containers": []obj{{"name": app, "image": img, "ports": []obj{{"containerPort": 8080}}}},
		},
		"status": obj{
			"phase": phase, "podIP": addr,
			"conditions":        []obj{{"type": "Ready", "status": map[bool]string{true: "True", false: "False"}[ready]}},
			"containerStatuses": []obj{{"name": app, "image": img, "ready": ready, "restartCount": restarts, "state": state}},
		},
	}
}

func (l *lab) api(id string, w http.ResponseWriter, r *http.Request) {
	path := strings.TrimSuffix(r.URL.Path, "/")
	watch := r.URL.Query().Get("watch") == "true" || r.URL.Query().Get("watch") == "1"
	l.log.Printf("%s %s watch=%t", id, path, watch)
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
		send(obj{"apiVersion": "v1", "kind": "Status", "status": "Failure", "code": code, "reason": reason, "message": "Simulated " + reason})
	}
	if id == "tunnel" && (r.TLS.ServerName != apiName || r.Host != apiName+":6443") {
		status(421, "WrongServerName")
		return
	}
	if mode == "unauthorized" || r.Header.Get("Authorization") != "Bearer synthetic-lab-token" {
		status(401, "Unauthorized")
		return
	}
	if mode == "forbidden" && strings.Contains(path, "/pods") {
		status(403, "Forbidden")
		return
	}
	if streamTest != nil && (r.Method == "POST" || r.Method == "GET") && (strings.HasSuffix(path, "/exec") || strings.HasSuffix(path, "/portforward")) {
		streamTest(w, r)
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
	case "/apis":
		send(obj{"kind": "APIGroupList", "groups": []any{}})
		return
	case "/api/v1":
		send(obj{"kind": "APIResourceList", "groupVersion": "v1", "resources": []obj{
			{"name": "pods", "kind": "Pod", "namespaced": true, "verbs": []string{"get", "list", "watch"}},
			{"name": "nodes", "kind": "Node", "namespaced": false, "verbs": []string{"get", "list"}},
			{"name": "namespaces", "kind": "Namespace", "namespaced": false, "verbs": []string{"get", "list"}},
			{"name": "pods/log", "kind": "Pod", "namespaced": true, "verbs": []string{"get"}},
		}})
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
	if len(parts) >= 5 && parts[2] == "namespaces" && parts[4] == "pods" {
		ns = parts[3]
	} else if path != "/api/v1/pods" {
		status(404, "NotFound")
		return
	}
	rev := l.rev()
	if watch {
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
		for {
			select {
			case <-r.Context().Done():
				return
			case <-timer.C:
				m := l.modeFor(id)
				if m == "blackhole" {
					continue
				}
				if m != "normal" && m != "nodes-forbidden" && m != "namespaces-forbidden" {
					return
				}
				if cur := l.rev(); cur > rev {
					rev = cur
					if ns == "" || ns == "default" {
						if err := json.NewEncoder(w).Encode(obj{"type": "MODIFIED", "object": l.pod(id, 0, rev)}); err != nil {
							return
						}
						w.(http.Flusher).Flush()
					}
				}
			}
		}
	}
	if len(parts) == 7 && parts[6] == "log" {
		w.Header().Set("Content-Type", "text/plain")
		for i := 0; i < 10; i++ {
			fmt.Fprintf(w, "%s INFO %s handled lab request %d 200 OK\n", l.start.Add(time.Duration(i-9)*time.Second).Format(time.RFC3339), parts[5], i)
		}
		if r.URL.Query().Get("follow") == "true" {
			w.(http.Flusher).Flush()
			tick := time.NewTicker(2 * time.Second)
			defer tick.Stop()
			for {
				select {
				case <-r.Context().Done():
					return
				case t := <-tick.C:
					if l.modeFor(id) == "blackhole" {
						continue
					}
					if _, err := fmt.Fprintf(w, "%s INFO GET /healthz 200 OK\n", t.UTC().Format(time.RFC3339)); err != nil {
						return
					}
					w.(http.Flusher).Flush()
				}
			}
		}
		return
	}
	items := []obj{}
	for i := 0; i < l.n; i++ {
		pod := l.pod(id, i, rev)
		meta := pod["metadata"].(obj)
		if ns != "" && meta["namespace"] != ns {
			continue
		}
		if len(parts) == 6 {
			if parts[5] == meta["name"] {
				send(pod)
				return
			}
			continue
		}
		items = append(items, pod)
	}
	if len(parts) == 6 {
		status(404, "NotFound")
		return
	}
	send(obj{"kind": "PodList", "apiVersion": "v1", "metadata": obj{"resourceVersion": strconv.FormatInt(rev, 10)}, "items": items})
}
