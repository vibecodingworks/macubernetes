package main

import (
	"encoding/base64"
	"mime"
	"net/http"
	"strings"
	"time"
)

// Synthetic data only. A list is never allowed to return Secret contents.
// Even a direct request for a Helm release's stored payload is rejected.
type labSecret struct {
	ns, name                string
	release, version, state string
}

var testSecrets = []labSecret{
	{"default", "demo-settings", "", "", ""},
	{"platform", "image-pull", "", "", ""},
	{"default", "sh.helm.release.v1.demo.v1", "demo", "1", "superseded"},
	{"default", "sh.helm.release.v1.demo.v2", "demo", "2", "deployed"},
	{"platform", "sh.helm.release.v1.ingress.v1", "ingress", "1", "deployed"},
}

const demoSecretValue = "synthetic-demo-value"

func (s labSecret) metadata(id string, created time.Time) obj {
	m := obj{"name": s.name, "namespace": s.ns, "creationTimestamp": created.UTC().Format(time.RFC3339),
		"uid": id + "-secret-" + s.name, "resourceVersion": "108"}
	if s.release != "" {
		m["labels"] = obj{"owner": "helm", "name": s.release, "version": s.version, "status": s.state}
	}
	return m
}

func (l *lab) secret(id, path string, r *http.Request, w http.ResponseWriter, send func(any), status func(int, string)) bool {
	ns, name := "", ""
	if path != "/api/v1/secrets" {
		if !strings.HasPrefix(path, "/api/v1/namespaces/") {
			return false
		}
		parts := strings.Split(path[len("/api/v1/namespaces/"):], "/")
		if len(parts) == 1 && r.Method == http.MethodGet && l.modeFor(id) == "secret-postflight-unauthorized" {
			denied := l.opaque.denyNamespace.Load()
			if denied != nil && *denied == parts[0] && l.opaque.denyNamespace.CompareAndSwap(denied, nil) {
				status(http.StatusUnauthorized, "Unauthorized")
				return true
			}
		}
		if (len(parts) != 2 && len(parts) != 3) || parts[0] == "" || parts[1] != "secrets" {
			return false
		}
		ns = parts[0]
		if len(parts) == 3 {
			name = parts[2]
		}
	}
	mode := l.modeFor(id)
	if mode == "secrets-forbidden" || (mode == "reveal-forbidden" && name != "") {
		status(http.StatusForbidden, "Forbidden")
		return true
	}
	if r.Method != http.MethodGet {
		l.writeSecret(id, ns, name, mode, r, w, send, status)
		return true
	}
	q := r.URL.Query()
	if name == "" {
		media, params, err := mime.ParseMediaType(r.Header.Get("Accept"))
		if mode == "secrets-no-metadata" || err != nil || media != "application/json" || params["as"] != "PartialObjectMetadataList" || params["g"] != "meta.k8s.io" || params["v"] != "v1" {
			status(http.StatusNotAcceptable, "NotAcceptable")
			return true
		}
	}
	reply, code := l.readSecret(id, ns, name, mode, q.Get("fieldSelector"), q.Get("labelSelector"))
	if code != http.StatusOK {
		status(code, http.StatusText(code))
	} else {
		send(reply)
	}
	return true
}

func (l *lab) initialSecrets(id string) map[string]obj {
	rows := make(map[string]obj)
	for i, s := range testSecrets {
		meta := s.metadata(id, l.start.Add(time.Duration(i-8)*time.Hour))
		entry := obj{"apiVersion": "v1", "kind": "Secret", "metadata": meta}
		if s.release != "" {
			entry["type"] = "helm.sh/release.v1"
		} else {
			entry["type"] = "Opaque"
			entry["data"] = obj{"example": base64.StdEncoding.EncodeToString([]byte(demoSecretValue)), "sample.bin": "AP8="}
		}
		rows[s.ns+"/"+s.name] = entry
	}
	return rows
}
