package main

import (
	"bytes"
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/pem"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"syscall"
	"testing"
	"time"
)

func rotationProfile(t *testing.T, api *httptest.Server, user string) Profile {
	t.Helper()
	dir := t.TempDir()
	ca := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: api.Certificate().Raw})
	writeTestSource(t, filepath.Join(dir, "root.pem"), string(ca), 0600)
	config := strings.Replace(localConfigText, "https://local.invalid", api.URL+"/prefix\n    certificate-authority: root.pem", 1)
	return Profile{ID: "rotation", File: "managed://rotation", Context: "one", BaseDir: dir, ConfigText: config + user}
}

func TestPinnedCredentialFiles(t *testing.T) {
	// Rotate every file after resolve and before the first handshake. Even a
	// freshly created connection within this generation must use the old bytes.
	leaf, _, err := contextTLS()
	if err != nil {
		t.Fatal(err)
	}
	key, err := x509.MarshalPKCS8PrivateKey(leaf.PrivateKey)
	if err != nil {
		t.Fatal(err)
	}
	api := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer initial" || len(r.TLS.PeerCertificates) != 1 ||
			!bytes.Equal(r.TLS.PeerCertificates[0].Raw, leaf.Certificate[0]) {
			t.Error("transport used replacement credentials")
		}
		fmt.Fprint(w, "{}")
	}))
	api.TLS = &tls.Config{ClientAuth: tls.RequireAnyClientCert}
	api.StartTLS()
	defer api.Close()
	p := rotationProfile(t, api, `    token: fallback
    tokenFile: token
    client-certificate: user.pem
    client-key: key.pem
`)
	files := map[string]string{
		"token":    "initial\n",
		"user.pem": string(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: leaf.Certificate[0]})),
		"key.pem":  string(pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: key})),
	}
	for name, value := range files {
		writeTestSource(t, filepath.Join(p.BaseDir, name), value, 0600)
	}
	c, bad := resolve(t.Context(), p)
	if bad != nil || len(c.externalFiles) != 4 || c.cfg.BearerTokenFile != "" ||
		c.cfg.CAFile != "" || c.cfg.CertFile != "" || c.cfg.KeyFile != "" {
		t.Fatal("transport retained a mutable credential path", bad)
	}
	for i, file := range c.externalFiles {
		data, err := os.ReadFile(file.path)
		if err != nil {
			t.Fatal(err)
		}
		// Metadata alone must not trigger a reconnect for identical bytes.
		tmp := filepath.Join(p.BaseDir, "new")
		writeTestSource(t, tmp, string(data), 0600)
		if err := os.Rename(tmp, file.path); err != nil {
			t.Fatal(err)
		}
		if credentialsChanged(c.externalFiles[i:i+1], false) {
			t.Fatal("same credential invalidated the session")
		}
		writeTestSource(t, file.path, "replacement", 0600)
		if !credentialsChanged(c.externalFiles[i:i+1], false) {
			t.Fatal("rotation not detected")
		}
	}
	client, closeIdle, bad := c.client(nil)
	if bad != nil {
		t.Fatal(bad)
	}
	defer closeIdle()
	if bad := (&kube{http: client}).read(t.Context(), api.URL, 2*time.Second, &struct{}{}); bad != nil {
		t.Fatal(bad)
	}
}

func TestInvalidCredentialFileFailsClosed(t *testing.T) {
	dir := t.TempDir()
	p := Profile{File: "managed://fixture", BaseDir: dir, Context: "one"}
	writeTestSource(t, filepath.Join(dir, "empty"), " \n", 0600)
	writeTestSource(t, filepath.Join(dir, "large"), "", 0600)
	if err := os.Truncate(filepath.Join(dir, "large"), maxManagedBytes+1); err != nil {
		t.Fatal(err)
	}
	if err := syscall.Mkfifo(filepath.Join(dir, "pipe"), 0600); err != nil {
		t.Fatal(err)
	}
	for _, name := range []string{"empty", "large", "pipe", "missing", "."} {
		p.ConfigText = localConfigText + "    token: fallback-canary\n    tokenFile: " + name + "\n"
		if _, bad := resolve(t.Context(), p); bad == nil || bad.stage != "auth" || strings.Contains(bad.message, "canary") {
			t.Fatal("invalid token file silently accepted or exposed", name)
		}
	}
}

func TestTokenRotationExpiresPreview(t *testing.T) {
	t.Parallel()
	lab := &mutationLab{t: t, obj: decodeWorkload([]byte(sampleWorkload))}
	api := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.URL.Path == "/prefix/version":
			switch r.Header.Get("Authorization") {
			case "Bearer first":
				fmt.Fprint(w, `{"gitVersion":"old"}`)
			case "Bearer second":
				fmt.Fprint(w, `{"gitVersion":"new"}`)
			default:
				w.WriteHeader(401)
			}
		case r.URL.Query().Get("watch") == "true":
			w.(http.Flusher).Flush()
			<-r.Context().Done()
		case r.URL.Path == "/prefix/api/v1/pods":
			fmt.Fprint(w, `{"kind":"PodList","metadata":{"resourceVersion":"1"},"items":[]}`)
		default:
			lab.serve(w, r)
		}
	}))
	defer api.Close()
	p := rotationProfile(t, api, "    tokenFile: token\n")
	token := filepath.Join(p.BaseDir, "token")
	writeTestSource(t, token, "first", 0600)
	srv := &server{token: "test", active: make(map[string]subscription)}
	ctx, cancel := context.WithCancel(t.Context())
	out := make(chan Event, 32)
	s := session{p: p, emit: func(e Event) {
		select {
		case out <- e:
		case <-ctx.Done():
		}
	}, expose: func(live *activeClient) {
		srv.mu.Lock()
		srv.active[p.ID] = subscription{live: live}
		srv.mu.Unlock()
	}}
	done := make(chan struct{})
	go func() { defer close(done); s.run(ctx) }()
	defer func() { cancel(); <-done }()
	old := expect(t, out, "online", 3*time.Second)
	live := srv.currentClient(p)
	q := previewFixture(t, srv, mutationRequest{Profile: p, Namespace: "development", Name: "web",
		UID: "u1", Resource: "deployments", Action: "restart"})
	writeTestSource(t, token+".new", "second\n", 0600)
	if err := os.Rename(token+".new", token); err != nil {
		t.Fatal(err)
	}
	next := expect(t, out, "online", 4*time.Second)
	if old.Version != "old" || next.Version != "new" || old.CredentialScope == "" ||
		next.CredentialScope == "" || old.CredentialScope == next.CredentialScope ||
		live == nil || live.lifetime.Err() == nil || srv.currentClient(p) == live {
		t.Fatal("credential rotation did not replace the connection and cache scope")
	}
	if result := callMutation(t, srv, "commitMutation", q); result.State != "error" {
		t.Fatal("accepted a preview from another identity")
	}
	lab.expect(t, 1, 0)
	q = previewFixture(t, srv, mutationRequest{Profile: p, Namespace: "development", Name: "web",
		UID: "u1", Resource: "deployments", Action: "restart"})
	if result := callMutation(t, srv, "commitMutation", q); result.State != "committed" {
		t.Fatal("fresh confirmation was not accepted")
	}
	lab.expect(t, 2, 1)
}

func TestExecExpirationInterruptsBlockedList(t *testing.T) {
	t.Parallel()
	var stalled atomic.Bool
	api := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.URL.Path == "/prefix/version":
			fmt.Fprint(w, "{}")
		case r.Header.Get("Authorization") == "Bearer initial":
			stalled.Store(true)
			<-r.Context().Done()
		case r.Header.Get("Authorization") != "Bearer renewed":
			w.WriteHeader(401)
		case r.URL.Query().Get("watch") == "true":
			w.(http.Flusher).Flush()
			<-r.Context().Done()
		default:
			fmt.Fprint(w, `{"kind":"PodList","metadata":{"resourceVersion":"1"},"items":[]}`)
		}
	}))
	t.Cleanup(api.Close)
	p := rotationProfile(t, api, `    exec:
      apiVersion: client.authentication.k8s.io/v1
      command: ./fixture
      interactiveMode: Never
      provideClusterInfo: true
`)
	infos, err := Inspect(p)
	if err != nil || len(infos) != 2 || infos[0].ExecDigest == "" {
		t.Fatal("cannot inspect fixture plugin", err)
	}
	p.TrustExec, p.ExecDigest = true, infos[0].ExecDigest
	script := fmt.Sprintf(`#!/bin/sh
case "$KUBERNETES_EXEC_INFO" in *certificate-authority-data*LS0t*) ;; *) exit 1 ;; esac
if [ ! -f "$0.used" ]; then
  touch "$0.used"
  echo '{"apiVersion":"client.authentication.k8s.io/v1","kind":"ExecCredential","status":{"token":"initial","expirationTimestamp":"%s"}}'
else
  echo '{"apiVersion":"client.authentication.k8s.io/v1","kind":"ExecCredential","status":{"token":"renewed"}}'
fi
`, time.Now().Add(2200*time.Millisecond).UTC().Format(time.RFC3339Nano))
	writeTestSource(t, filepath.Join(p.BaseDir, "fixture"), script, 0700)
	feed, _ := events(t, p)
	first := expect(t, feed, "syncing", 2*time.Second)
	next := expect(t, feed, "online", 5*time.Second)
	if !stalled.Load() || first.CredentialScope == "" || first.CredentialScope == next.CredentialScope {
		t.Fatal("expired credential did not interrupt the old List and renew")
	}
}
