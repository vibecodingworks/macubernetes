package main

import (
	"encoding/base64"
	"encoding/json"
	"io"
	"mime"
	"net/http"
	"slices"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"k8s.io/apimachinery/pkg/util/validation"
)

// One bounded in-memory store per synthetic cluster. The lock covers the
// precondition and publication as one operation, never an HTTP read or write.
// Published snapshots are immutable. No request body or response is logged.
type opaqueStore struct {
	mu                sync.Mutex
	clusters          map[string]*opaqueCluster
	previews, commits atomic.Int64
	denyNamespace     atomic.Pointer[string]
}

type opaqueCluster struct {
	version int
	rows    map[string]obj
}

func (l *lab) secretsLocked(id string) *opaqueCluster {
	s := &l.opaque
	if s.clusters == nil {
		s.clusters = make(map[string]*opaqueCluster)
	}
	if s.clusters[id] == nil {
		s.clusters[id] = &opaqueCluster{version: 108, rows: l.initialSecrets(id)}
	}
	return s.clusters[id]
}

func guardMode(mode string) obj {
	switch mode {
	case "secret-immutable":
		return obj{"immutable": true}
	case "secret-managed":
		return obj{"metadata": obj{"managedFields": []obj{{"manager": "lab-controller"}}}}
	case "secret-finalizer":
		return obj{"metadata": obj{"finalizers": []string{"lab.example.invalid/cleanup"}}}
	case "secret-owned":
		return obj{"metadata": obj{"ownerReferences": []obj{{"apiVersion": "v1", "kind": "Pod", "name": "owned-by-lab", "uid": "lab-test-owner"}}}}
	case "secret-protected":
		return obj{"metadata": obj{"annotations": obj{"macubernetes.io/protect": "true"}}}
	case "secret-nonopaque":
		return obj{"type": "kubernetes.io/tls"}
	case "secret-helm":
		return obj{"metadata": obj{"labels": obj{"owner": "helm"}}}
	}
	return nil
}

func (l *lab) readSecret(id, ns, name, mode, field, label string) (obj, int) {
	l.opaque.mu.Lock()
	defer l.opaque.mu.Unlock()
	cluster := l.secretsLocked(id)
	if name != "" {
		item := cluster.rows[ns+"/"+name]
		if item == nil {
			return nil, 404
		}
		if item["type"] != "Opaque" {
			return nil, 403
		}
		switch mode {
		case "reveal-replaced":
			item = mergeFields(item, obj{"metadata": obj{"uid": "replaced-lab-object"}})
		case "write-stale":
			item = mergeFields(item, obj{"metadata": obj{"resourceVersion": "999999"}})
		default:
			if patch := guardMode(mode); patch != nil {
				item = mergeFields(item, patch)
			}
		}
		l.secretGets.Add(1)
		return item, 200
	}
	var paths []string
	for path, row := range cluster.rows {
		itemNS, itemName, _ := strings.Cut(path, "/")
		if ns != "" && ns != itemNS || field != "" && field != "metadata.name="+itemName {
			continue
		}
		if label != "" && (label != "owner=helm" || row["type"] != "helm.sh/release.v1") {
			continue
		}
		paths = append(paths, path)
	}
	sort.Strings(paths)
	items := make([]obj, 0, len(paths))
	for _, path := range paths {
		items = append(items, obj{"metadata": cluster.rows[path]["metadata"]})
	}
	return obj{"apiVersion": "meta.k8s.io/v1", "kind": "PartialObjectMetadataList", "metadata": obj{"resourceVersion": strconv.Itoa(cluster.version)}, "items": items}, 200
}

func (l *lab) writeSecret(id, ns, name, mode string, r *http.Request, w http.ResponseWriter, send func(any), status func(int, string)) {
	if ns == "system" {
		status(http.StatusForbidden, "Forbidden")
		return
	}
	if !slices.Contains(namespaces, ns) {
		status(404, "NotFound")
		return
	}
	q := r.URL.Query()
	dry := q.Get("dryRun") == "All"
	if (q.Has("dryRun") && !dry) || q.Has("force") {
		status(400, "BadRequest")
		return
	}
	want := "application/json"
	switch {
	case r.Method == "POST" && name == "":
	case r.Method == "PATCH" && name != "":
		want = "application/merge-patch+json"
	case r.Method == "DELETE" && name != "":
	default:
		status(405, "MethodNotAllowed")
		return
	}
	if media, _, _ := mime.ParseMediaType(r.Header.Get("Content-Type")); media != want {
		status(415, "UnsupportedMediaType")
		return
	}
	const maxBody = 1 << 20
	raw, err := io.ReadAll(io.LimitReader(r.Body, maxBody+1))
	defer clear(raw)
	var body obj
	if err != nil || len(raw) > maxBody || json.Unmarshal(raw, &body) != nil || body == nil {
		status(400, "BadRequest")
		return
	}
	if dry {
		l.opaque.previews.Add(1)
	} else {
		l.opaque.commits.Add(1)
	}
	switch {
	case mode == "write-forbidden" || guardMode(mode) != nil:
		status(403, "Forbidden")
		return
	case !dry && mode == "write-conflict":
		status(409, "Conflict")
		return
	case !dry && mode == "write-missing":
		status(404, "NotFound")
		return
	}
	next, code := l.commitSecret(id, r.Method, ns, name, body, dry)
	if code != 200 && code != 201 {
		status(code, http.StatusText(code))
		return
	}
	if mode == "write-unknown" && !dry {
		panic(http.ErrAbortHandler)
	}
	if mode == "secret-postflight-unauthorized" && !dry && code == http.StatusCreated {
		// Fail only the next identity check after a real, accepted Lab POST.
		// The Pod watch and the other cluster remain authenticated.
		l.opaque.denyNamespace.Store(&ns)
	}
	if mode == "secret-mutated" && dry && r.Method != "DELETE" {
		// Simulate admission modifying an unreviewed field, with no
		// persistent write and no additional Secret data.
		next = mergeFields(next, obj{"metadata": obj{"labels": obj{"unexpected": "true"}}})
	}
	if code == 201 {
		w.WriteHeader(http.StatusCreated)
	}
	send(next)
}

func (l *lab) commitSecret(id, method, ns, name string, body obj, dry bool) (obj, int) {
	meta, _ := body["metadata"].(obj)
	if method == "POST" {
		name, _ = meta["name"].(string)
		if body["apiVersion"] != "v1" || body["kind"] != "Secret" || body["type"] != "Opaque" || meta["namespace"] != ns || len(body) != 5 || len(meta) != 2 {
			return nil, 422
		}
	}
	if len(validation.IsDNS1123Subdomain(name)) != 0 || strings.HasPrefix(name, "sh.helm.release.") ||
		strings.HasPrefix(name, "default-token-") || strings.HasPrefix(name, "bootstrap-token-") {
		return nil, 403
	}
	l.opaque.mu.Lock()
	defer l.opaque.mu.Unlock()
	cluster := l.secretsLocked(id)
	path := ns + "/" + name
	current := cluster.rows[path]
	version := strconv.Itoa(cluster.version + 1)
	code := 200
	if method == "POST" {
		if current != nil {
			return nil, 409
		}
		if len(cluster.rows) >= 64 {
			return nil, 429
		}
		code = 201
		meta = obj{"name": name, "namespace": ns, "uid": id + "-opaque-" + version, "creationTimestamp": time.Now().UTC().Format(time.RFC3339)}
		current = obj{"apiVersion": "v1", "kind": "Secret", "type": "Opaque", "metadata": meta, "data": obj{}}
	} else {
		if current == nil {
			return nil, 404
		}
		if current["type"] != "Opaque" {
			return nil, 403
		}
		pre := meta
		if method == "DELETE" {
			pre, _ = body["preconditions"].(obj)
			if body["propagationPolicy"] != "Background" {
				return nil, 422
			}
		} else if len(body) != 2 || len(meta) != 2 {
			return nil, 422
		}
		stored := current["metadata"].(obj)
		if pre["uid"] != stored["uid"] || pre["resourceVersion"] != stored["resourceVersion"] {
			return nil, 409
		}
		if method == "DELETE" {
			if !dry {
				cluster.version++
				delete(cluster.rows, path)
			}
			return obj{"apiVersion": "v1", "kind": "Status", "status": "Success", "details": obj{"name": name, "uid": stored["uid"]}}, 200
		}
	}
	patch, _ := body["data"].(obj)
	if !validSecretData(patch, method == "PATCH", 512<<10) || len(patch) > 64 || len(patch) == 0 {
		return nil, 422
	}
	updated := mergeFields(current, obj{"metadata": obj{"resourceVersion": version}, "data": patch})
	fields := updated["data"].(obj)
	if len(fields) == 0 || len(fields) > 4096 || !validSecretData(fields, false, 1<<20) {
		return nil, 422
	}
	if !dry {
		cluster.version++
		cluster.rows[path] = updated
	}
	return updated, code
}

func validSecretData(data obj, allowDelete bool, remaining int) bool {
	for key, val := range data {
		if len(validation.IsConfigMapKey(key)) != 0 {
			return false
		}
		if allowDelete && val == nil {
			continue
		}
		encoded, ok := val.(string)
		if !ok {
			return false
		}
		b, err := base64.StdEncoding.Strict().DecodeString(encoded)
		remaining -= len(b)
		clear(b)
		if err != nil || remaining < 0 {
			return false
		}
	}
	return true
}
