package main

import (
	"encoding/pem"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestListWatchPathAndEmptySnapshot(t *testing.T) {
	// Local CA path is relative to the kubeconfig. Also check that the original
	// gateway prefix survives LIST, pagination and WATCH, even with TLS active.
	srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != "GET" || r.Header.Get("Authorization") != "Bearer test-local" || !strings.HasPrefix(r.Host, "127.0.0.1:") {
			http.Error(w, "unexpected request", 401)
			return
		}
		switch r.URL.Path {
		case "/prefix/version":
			fmt.Fprint(w, `{"gitVersion":"v1.33.0"}`)
		case "/prefix/api/v1/namespaces/ui/pods":
			q := r.URL.Query()
			switch {
			case q.Get("watch") == "true":
				if q.Get("resourceVersion") != "12" || q.Get("allowWatchBookmarks") != "true" {
					http.Error(w, "bad watch", 400)
					return
				}
				w.WriteHeader(200)
				w.(http.Flusher).Flush()
				for i, id := range []string{"one", "two"} {
					fmt.Fprintf(w, `{"type":"DELETED","object":{"metadata":{"uid":%q,"resourceVersion":"%d"}}}`+"\n", id, 13+i)
				}
				w.(http.Flusher).Flush()
				<-r.Context().Done()
			case q.Get("continue") == "with space&":
				fmt.Fprint(w, `{"kind":"PodList","metadata":{"resourceVersion":"12"},"items":[{"metadata":{"uid":"two","name":"bb","namespace":"ui"}}]}`)
			default:
				fmt.Fprint(w, `{"kind":"PodList","metadata":{"resourceVersion":"12","continue":"with space&"},"items":[{"metadata":{"uid":"one","name":"aa","namespace":"ui"},"spec":{"containers":[{"name":"test","image":"test:1"}]},"status":{"phase":"Running","containerStatuses":[{"ready":true,"restartCount":2}]}}]}`)
			}
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()
	dir := t.TempDir()
	ca := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: srv.Certificate().Raw})
	if err := os.WriteFile(filepath.Join(dir, "ca.pem"), ca, 0600); err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(dir, "config")
	config := fmt.Sprintf(`apiVersion: v1
kind: Config
current-context: test
clusters:
- name: k
  cluster:
    server: %s/prefix/
    certificate-authority: ca.pem
contexts:
- name: test
  context: {cluster: k, user: auth}
users:
- name: auth
  user: {token: test-local}
`, srv.URL)
	if err := os.WriteFile(path, []byte(config), 0600); err != nil {
		t.Fatal(err)
	}
	feed, stop := events(t, Profile{File: path, Namespace: "ui"})
	defer stop()
	e := expect(t, feed, "online", 4*time.Second)
	if len(e.Pods) != 2 || e.Pods[0].Ready != "1/1" || e.Pods[0].Restarts != 2 || e.Version != "v1.33.0" {
		t.Fatalf("bad initial snapshot: %+v", e)
	}
	empty := expect(t, feed, "online", 2*time.Second)
	if empty.Pods == nil || len(empty.Pods) != 0 {
		t.Fatal("empty snapshot omitted")
	}
}
