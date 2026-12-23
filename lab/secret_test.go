package main

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"io"
	"os"
	"strings"
	"testing"
	"time"
)

type secretRow struct {
	Namespace, Name, UID, Status string
	Helm                         bool
	Revision                     int
}
type secretReply struct {
	Items        []secretRow
	Values       []struct{ Key, Value, Encoding string }
	Stage, Error string
}

func (c engineClient) extra(t *testing.T, cmd string, q obj, stage string) secretReply {
	t.Helper()
	body := c.call(t, cmd, q, 7*time.Second)
	var reply secretReply
	if json.Unmarshal([]byte(body), &reply) != nil || reply.Stage != stage || (reply.Error == "") != (stage == "") {
		t.Fatalf("%s: stage %q, expected %q", cmd, reply.Stage, stage)
	}
	if cmd != "revealSecret" || stage != "" {
		if strings.Contains(body, demoSecretValue) || strings.Contains(body, base64.StdEncoding.EncodeToString([]byte(demoSecretValue))) || len(reply.Values) > 0 {
			t.Fatal("unexpected Secret contents in metadata or error")
		}
	}
	return reply
}

func checkSecretMetadata(t *testing.T, c engineClient, profile obj) obj {
	t.Helper()
	q := obj{"profile": profile, "namespace": "default"}
	helm := c.extra(t, "helm", q, "").Items
	if len(helm) != 2 || helm[0].Name != "demo" || helm[0].Namespace != "default" || helm[0].Revision != 2 || helm[0].Status != "deployed" || !helm[0].Helm || helm[1].Revision != 1 || helm[1].Status != "superseded" {
		t.Fatal("incorrect Helm metadata or revision ordering")
	}
	var chosen secretRow
	for _, row := range c.extra(t, "secrets", q, "").Items {
		if row.Name == "demo-settings" {
			chosen = row
		}
		if strings.HasPrefix(row.Name, "sh.helm.release.") {
			c.extra(t, "revealSecret", obj{"profile": profile, "namespace": "default", "name": row.Name, "uid": row.UID, "confirm": true}, "config")
		}
	}
	if chosen.UID == "" || chosen.Helm || chosen.Namespace != "default" {
		t.Fatal("expected a regular sample Secret")
	}
	q["name"], q["uid"] = chosen.Name, chosen.UID
	c.extra(t, "revealSecret", q, "config")
	q["confirm"], q["uid"] = true, "old-"+chosen.UID
	c.extra(t, "revealSecret", q, "stale")
	q["uid"] = chosen.UID
	v := c.extra(t, "revealSecret", q, "").Values
	if len(v) != 2 || v[0].Key != "example" || v[0].Value != demoSecretValue || v[0].Encoding != "UTF-8" || v[1].Encoding != "Base64" || v[1].Value != "AP8=" {
		t.Fatal("incorrect data for the explicitly confirmed synthetic Secret")
	}
	return q
}

func TestEngineSecretMetadata(t *testing.T) {
	bin := os.Getenv("KH_ENGINE")
	if bin == "" {
		t.Skip("set KH_ENGINE for metadata tests")
	}
	l, err := setup(t.TempDir(), 20, io.Discard)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(l.close)
	c := startEngine(t, bin, l)
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	tunnel := l.tunnelProfile("meta-ssh")
	direct := obj{"id": "meta-direct", "file": l.files.Kubeconfig, "context": "direct-lab"}
	for _, p := range []obj{direct, tunnel} {
		c.subscribe(t, ctx, p).wait(t, "online", 8*time.Second)
		gets := l.secretGets.Load()
		if len(c.extra(t, "secrets", obj{"profile": p}, "").Items) != len(testSecrets) || len(c.extra(t, "helm", obj{"profile": p}, "").Items) != 3 {
			t.Fatal("incorrect cross-namespace metadata")
		}
		q := checkSecretMetadata(t, c, p)
		if l.secretGets.Load()-gets != 1 {
			t.Fatal("expected exactly one data-bearing GET")
		}
		if p["id"] == tunnel["id"] {
			l.setMode(t, "reveal-forbidden")
			c.extra(t, "revealSecret", q, "rbac")
			for mode, stage := range map[string]string{"secrets-forbidden": "rbac", "secrets-no-metadata": "metadata"} {
				l.setMode(t, mode)
				for _, cmd := range []string{"secrets", "helm"} {
					c.extra(t, cmd, obj{"profile": p}, stage)
				}
				c.extra(t, "revealSecret", q, stage)
				c.extra(t, "helm", obj{"profile": direct}, "")
			}
			if l.secretGets.Load()-gets != 1 {
				t.Fatal("unexpected Secret access after authorization failure")
			}
			l.setMode(t, "reveal-replaced")
			c.extra(t, "revealSecret", q, "stale")
			if l.secretGets.Load()-gets != 2 {
				t.Fatal("expected a data-bearing GET but no exposed value after identity changed")
			}
			l.setMode(t, "normal")
		}
	}
}

// All data submitted here is synthetic. No release payload is stored.
func checkRealSecrets(t *testing.T, c engineClient, profile obj, id string, request func(string, string, string) (int, string)) {
	t.Helper()
	for _, s := range testSecrets {
		if s.ns != "default" {
			continue
		}
		m := s.metadata(id, time.Now())
		for _, k := range []string{"resourceVersion", "uid", "creationTimestamp"} {
			delete(m, k)
		}
		item := obj{"metadata": m, "kind": "Secret", "apiVersion": "v1", "type": "Opaque"}
		if s.release == "" {
			item["data"] = obj{"example": base64.StdEncoding.EncodeToString([]byte(demoSecretValue)), "sample.bin": "AP8="}
		} else {
			item["type"] = "helm.sh/release.v1"
		}
		body, _ := json.Marshal(item)
		if code, _ := request("POST", "/api/v1/namespaces/default/secrets", string(body)); code != 201 {
			t.Fatal("synthetic Secret creation failed", code)
		}
	}
	checkSecretMetadata(t, c, profile)
	t.Log("verified metadata-only Secret and Helm history, selective confirmed synthetic data read")
}
