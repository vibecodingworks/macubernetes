package main

import (
	"encoding/json"
	"io"
	"mime"
	"net/http"
	"reflect"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
)

// Older API servers increment this server-generated annotation whenever
// a DaemonSet template changes. Other annotations must be preserved.
const daemonGeneration = "deprecated.daemonset.template.generation"

// This map only ever contains the small predefined fixture set. It is
// ephemeral and independent per cluster. An explicit nil is a tombstone.
// Published objects are immutable, allowing HTTP responses outside the lock.
type workloadStore struct {
	mu                sync.Mutex
	rows              map[string]obj
	revision          int
	podWrites         map[string]map[int]int
	previews, commits atomic.Int64
}

func (r catalogKind) mutable() bool {
	return r.kind == "Deployment" || r.kind == "StatefulSet" || r.kind == "DaemonSet"
}

func (l *lab) currentSample(id string, r catalogKind, i int) obj {
	if !r.mutable() && !r.editable() {
		return l.sampleResource(id, r, i)
	}
	l.workloads.mu.Lock()
	defer l.workloads.mu.Unlock()
	_, current := l.lookupLocked(id, r, i)
	return current
}

func (l *lab) lookupLocked(id string, r catalogKind, i int) (string, obj) {
	if r.kind == "Pod" {
		return podKey(id, i), l.podLocked(id, i, podManifestRevision)
	}
	key := id + "/" + r.resource + "/" + apps[i]
	if saved, ok := l.workloads.rows[key]; ok {
		return key, saved
	}
	return key, l.sampleResource(id, r, i)
}

// The lab models the edits the app emits. It has no controller, field
// ownership reconciliation, rollout or admission chain. The separate,
// opt-in control-plane tests exercise the real Kubernetes implementations.
func mergeFields(old, patch obj) obj {
	next := make(obj, len(old)+len(patch))
	for k, v := range old {
		next[k] = v
	}
	for k, v := range patch {
		if v == nil {
			delete(next, k)
		} else if fields, ok := v.(obj); ok {
			current, _ := next[k].(obj)
			next[k] = mergeFields(current, fields)
		} else {
			next[k] = v
		}
	}
	return next
}

func labTarget(path string) (catalogKind, int, bool) {
	rest, ok := strings.CutPrefix(path, "/apis/apps/v1/namespaces/")
	parts := strings.Split(rest, "/")
	if ok && len(parts) == 3 {
		for _, r := range catalogKinds {
			if !r.mutable() || r.resource != parts[1] {
				continue
			}
			for _, i := range r.apps {
				if parts[0] == podNamespace(i) && parts[2] == apps[i] {
					return r, i, true
				}
			}
		}
	}
	return catalogKind{}, 0, false
}

func (l *lab) mutate(id, path string, req *http.Request, send func(any), status func(int, string)) {
	r, index, ok := labTarget(path)
	if !ok && req.Method == "PATCH" {
		r, index, ok = l.editTarget(id, path)
	}
	if !ok {
		status(405, "MethodNotAllowed")
		return
	}
	q := req.URL.Query()
	dry := q.Get("dryRun") == "All"
	if (q.Has("dryRun") && !dry) || q.Get("force") == "true" {
		status(400, "BadRequest")
		return
	}
	resourceType, _, _ := mime.ParseMediaType(req.Header.Get("Content-Type"))
	deleting := req.Method == "DELETE"
	applying := resourceType == "application/apply-patch+yaml"
	if applying && r.editable() {
		status(415, "UnsupportedMediaType")
		return
	}
	if (deleting && resourceType != "application/json") || (!deleting && !applying && resourceType != "application/merge-patch+json") {
		status(415, "UnsupportedMediaType")
		return
	}
	if applying && q.Get("fieldManager") != "macubernetes" {
		status(400, "BadRequest")
		return
	}
	const capBytes = 512 << 10
	raw, err := io.ReadAll(io.LimitReader(req.Body, capBytes+1))
	var patch obj
	if err != nil || len(raw) > capBytes || json.Unmarshal(raw, &patch) != nil {
		status(400, "BadRequest")
		return
	}
	if dry {
		l.workloads.previews.Add(1)
	} else {
		l.workloads.commits.Add(1)
	}
	mode := l.modeFor(id)
	switch {
	case mode == "logs-deleted" && r.kind == "Pod" && index == 0:
		status(404, "NotFound")
		return
	case mode == "write-forbidden":
		status(403, "Forbidden")
		return
	case mode == "write-invalid":
		status(422, "Invalid")
		return
	case mode == "write-conflict" && !dry:
		status(409, "Conflict")
		return
	case mode == "write-missing" && !dry:
		status(404, "NotFound")
		return
	}
	next, code := l.applyLabChange(id, r, index, patch, dry, deleting, applying)
	if code != 200 {
		status(code, http.StatusText(code))
		return
	}
	if !dry && mode == "write-unknown" {
		// Simulate loss of the response after storage has changed. net/http
		// aborts this response without emitting any synthetic HTTP status.
		panic(http.ErrAbortHandler)
	}
	send(next)
}

func hasField(object obj, key string) bool { _, ok := object[key]; return ok }

func (l *lab) applyLabChange(id string, r catalogKind, index int, patch obj, dry, deleting, applying bool) (obj, int) {
	s := &l.workloads
	s.mu.Lock()
	defer s.mu.Unlock()
	key, current := l.lookupLocked(id, r, index)
	if current == nil {
		return nil, 404
	}
	meta := current["metadata"].(obj)
	pre, _ := patch["metadata"].(obj)
	if deleting {
		pre, _ = patch["preconditions"].(obj)
		if patch["propagationPolicy"] != "Background" {
			return nil, 400
		}
	} else if applying {
		if patch["kind"] != r.kind || patch["apiVersion"] != r.version || pre["name"] != meta["name"] || pre["namespace"] != meta["namespace"] {
			return nil, 422
		}
	}
	if !deleting && (hasField(pre, "annotations") || hasField(pre, "finalizers") || hasField(pre, "ownerReferences")) {
		return nil, 422
	}
	if pre["uid"] != meta["uid"] || pre["resourceVersion"] != meta["resourceVersion"] {
		return nil, 409
	}
	next := current
	if r.editable() {
		if deleting || applying {
			return nil, 405
		}
		var ok bool
		next, ok = editSample(r, current, patch)
		if !ok {
			return nil, 422
		}
	} else if !deleting {
		spec, ok := patch["spec"].(obj)
		if hasField(patch, "spec") && !ok || patch["status"] != nil {
			return nil, 422
		}
		if replicas, found := spec["replicas"]; found {
			n, ok := replicas.(float64)
			if !ok || n < 0 || n > 100000 || float64(int(n)) != n || r.kind == "DaemonSet" {
				return nil, 422
			}
		}
		next = mergeFields(current, patch)
		if r.kind == "DaemonSet" && !reflect.DeepEqual(next["spec"].(obj)["template"], current["spec"].(obj)["template"]) {
			generation, _ := strconv.Atoi(meta["annotations"].(obj)[daemonGeneration].(string))
			next = mergeFields(next, obj{"metadata": obj{"annotations": obj{daemonGeneration: strconv.Itoa(generation + 1)}}})
		}
		metadata := next["metadata"].(obj)
		if metadata["name"] != meta["name"] || metadata["namespace"] != meta["namespace"] || next["kind"] != r.kind || next["apiVersion"] != r.version {
			return nil, 422
		}
	}
	if dry {
		return next, 200
	}
	if s.rows == nil {
		s.rows = make(map[string]obj)
	}
	s.revision++
	if deleting {
		s.rows[key] = nil
	} else {
		next["metadata"].(obj)["resourceVersion"] = strconv.Itoa(firstWriteVersion + s.revision)
		s.rows[key] = next
		if r.kind == "Pod" {
			if s.podWrites == nil {
				s.podWrites = make(map[string]map[int]int)
			}
			if s.podWrites[id] == nil {
				s.podWrites[id] = make(map[int]int)
			}
			s.podWrites[id][index] = firstWriteVersion + s.revision
		}
	}
	return next, 200
}
