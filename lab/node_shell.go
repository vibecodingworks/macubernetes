package main

import (
	"encoding/hex"
	"encoding/json"
	"io"
	"net/http"
	"slices"
	"strings"
)

const labNodeShellPrefix = "macubernetes-node-shell-"

var labNodeShellCommand = []string{
	"/bin/busybox", "nsenter", "-t", "1", "-m", "-u", "-i", "-n", "-r", "-w", "--", "/bin/sh", "-c",
	`cd / || exit; printf '%s\n' MACUBERNETES_SHELL_READY; exec /bin/sh -i`,
}

type labNodeShellPod struct {
	uid      string
	manifest obj
}

func (l *lab) nodeShellPod(id, namespace, name string) *labNodeShellPod {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.nodeShells[id+"/"+namespace+"/"+name]
}

// Node Shell Pods exist only in the Lab's memory. Exec reuses the literal demo shell.
func (l *lab) nodeShellAPI(id, path string, w http.ResponseWriter, r *http.Request, send func(any), status func(int, string)) bool {
	parts := strings.Split(strings.Trim(path, "/"), "/")
	if len(parts) < 5 || parts[0] != "api" || parts[1] != "v1" || parts[2] != "namespaces" || parts[4] != "pods" {
		return false
	}
	namespace := parts[3]
	if len(parts) == 5 && r.Method == http.MethodPost {
		l.createNodeShellPod(id, namespace, w, r, send, status)
		return true
	}
	if len(parts) != 6 || !strings.HasPrefix(parts[5], labNodeShellPrefix) {
		return false
	}
	name := parts[5]
	pod := l.nodeShellPod(id, namespace, name)
	if pod == nil {
		status(http.StatusNotFound, "NotFound")
		return true
	}
	switch r.Method {
	case http.MethodGet:
		send(pod.manifest)
	case http.MethodDelete:
		var options struct{ Preconditions struct{ UID string } }
		if json.NewDecoder(io.LimitReader(r.Body, 4096)).Decode(&options) != nil || options.Preconditions.UID != pod.uid {
			status(http.StatusConflict, "Conflict")
			return true
		}
		key := id + "/" + namespace + "/" + name
		l.mu.Lock()
		if l.nodeShells[key] == pod {
			delete(l.nodeShells, key)
		}
		l.mu.Unlock()
		send(obj{"apiVersion": "v1", "kind": "Status", "status": "Success"})
	default:
		status(http.StatusMethodNotAllowed, "MethodNotAllowed")
	}
	return true
}

func (l *lab) createNodeShellPod(id, namespace string, w http.ResponseWriter, r *http.Request, send func(any), status func(int, string)) {
	var manifest obj
	if json.NewDecoder(io.LimitReader(r.Body, 16384)).Decode(&manifest) != nil {
		status(http.StatusBadRequest, "Invalid")
		return
	}
	metadata, _ := manifest["metadata"].(obj)
	name, _ := metadata["name"].(string)
	suffix, prefixed := strings.CutPrefix(name, labNodeShellPrefix)
	if !prefixed {
		status(http.StatusMethodNotAllowed, "MethodNotAllowed")
		return
	}
	if _, err := hex.DecodeString(suffix); len(suffix) != 32 || err != nil {
		status(http.StatusBadRequest, "Invalid")
		return
	}
	if l.modeFor(id) == "node-shell-forbidden" {
		status(http.StatusForbidden, "Forbidden")
		return
	}
	spec, _ := manifest["spec"].(obj)
	node, _ := spec["nodeName"].(string)
	knownNode := false
	for i := 1; i <= 5; i++ {
		if node == nodeName(id, i) {
			knownNode = true
			break
		}
	}
	if !knownNode || !slices.Contains(namespaces, namespace) || manifest["kind"] != "Pod" || metadata["namespace"] != namespace {
		status(http.StatusBadRequest, "Invalid")
		return
	}
	uid := "lab-" + id + "-" + name
	metadata["uid"] = uid
	metadata["resourceVersion"] = "100"
	manifest["status"] = obj{
		"phase":             "Running",
		"containerStatuses": []obj{{"name": "node-shell", "ready": true, "state": obj{"running": obj{}}}},
	}
	key := id + "/" + namespace + "/" + name
	l.mu.Lock()
	if l.nodeShells == nil {
		l.nodeShells = make(map[string]*labNodeShellPod)
	}
	conflict := l.nodeShells[key] != nil
	full := len(l.nodeShells) >= 32
	if !conflict && !full {
		l.nodeShells[key] = &labNodeShellPod{uid: uid, manifest: manifest}
	}
	l.mu.Unlock()
	if conflict {
		status(http.StatusConflict, "AlreadyExists")
		return
	}
	if full {
		status(http.StatusTooManyRequests, "TooManyRequests")
		return
	}
	w.WriteHeader(http.StatusCreated)
	send(manifest)
}
