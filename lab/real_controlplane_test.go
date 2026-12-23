// Optional integration test. Launch only explicitly selected, local envtest
// binaries with throwaway keys, a private data directory and loopback ports.
// No ambient kubeconfig, cloud credentials, kubelet or scheduler are used.
package main

import (
	"bytes"
	"context"
	"crypto/rand"
	"crypto/rsa"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/hex"
	"encoding/json"
	"encoding/pem"
	"fmt"
	"io"
	"log"
	"math/big"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/vibecodingworks/macubernetes/engine/pb"
	"golang.org/x/crypto/ssh"
	"google.golang.org/grpc"
	"google.golang.org/grpc/credentials/insecure"
)

func TestRealControlPlane(t *testing.T) {
	assets, path, root := os.Getenv("KH_REAL_ASSETS"), os.Getenv("KH_ENGINE"), os.Getenv("KH_REAL_TMP")
	if assets == "" || path == "" || root == "" {
		t.Skip("set KH_REAL_ASSETS, KH_ENGINE and KH_REAL_TMP (absolute paths)")
	}
	for _, p := range []string{assets, path, root} {
		if !filepath.IsAbs(p) {
			t.Fatal("absolute paths required")
		}
	}
	for _, id := range []string{"direct", "ssh"} {
		t.Run(id, func(t *testing.T) {
			t.Parallel()
			d, err := os.MkdirTemp(root, "ap-")
			if err != nil {
				t.Fatal(err)
			}
			t.Cleanup(func() { os.RemoveAll(d) })
			c := isolatedAPI{t: t, dir: d}
			c.run(assets, path, id)
		})
	}
}

type isolatedAPI struct {
	t   *testing.T
	dir string
}

func (c isolatedAPI) write(name string, data []byte) string {
	c.t.Helper()
	path := filepath.Join(c.dir, name)
	if err := os.WriteFile(path, data, 0600); err != nil {
		c.t.Fatal(err)
	}
	return path
}
func (c isolatedAPI) secret() string {
	b := make([]byte, 32)
	if _, err := rand.Read(b); err != nil {
		c.t.Fatal(err)
	}
	return hex.EncodeToString(b)
}
func (c isolatedAPI) launch(path string, args ...string) io.WriteCloser {
	t := c.t
	t.Helper()
	cmd := exec.Command(path, args...)
	cmd.Dir = c.dir
	cmd.Env = []string{"PATH=/usr/bin:/bin", "HOME=" + c.dir, "TMPDIR=" + c.dir, "NO_PROXY=*", "KUBECONFIG=" + filepath.Join(c.dir, "unused")}
	f, err := os.OpenFile(filepath.Join(c.dir, filepath.Base(path)+".log"), os.O_CREATE|os.O_WRONLY, 0600)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	cmd.Stdout = f
	cmd.Stderr = f
	pipe, err := cmd.StdinPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err = cmd.Start(); err != nil {
		t.Fatal(err)
	}
	done := make(chan struct{})
	go func() { cmd.Wait(); close(done) }()
	t.Cleanup(func() {
		pipe.Close()
		cmd.Process.Signal(syscall.SIGTERM)
		select {
		case <-done:
		case <-time.After(3 * time.Second):
			cmd.Process.Kill()
			<-done
		}
		if t.Failed() {
			b, _ := os.ReadFile(f.Name())
			if len(b) > 800 {
				b = b[len(b)-800:]
			}
			t.Log(filepath.Base(path), string(b))
		}
	})
	return pipe
}
func (c isolatedAPI) listener() net.Listener {
	l, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		c.t.Fatal(err)
	}
	return l
}
func (c isolatedAPI) sshProfile(endpoint string, p obj) *lab {
	t := c.t
	host, _, err := sshKey()
	if err != nil {
		t.Fatal(err)
	}
	client, private, err := sshKey()
	if err != nil {
		t.Fatal(err)
	}
	config := &ssh.ServerConfig{PublicKeyCallback: func(conn ssh.ConnMetadata, key ssh.PublicKey) (*ssh.Permissions, error) {
		if conn.User() == "lab" && bytes.Equal(client.PublicKey().Marshal(), key.Marshal()) {
			return nil, nil
		}
		return nil, fmt.Errorf("invalid test identity")
	}}
	config.AddHostKey(host)
	listener := c.listener()
	port := listener.Addr().(*net.TCPAddr).Port
	// The lab permits only api.macubernetes.invalid:6443. Its destination is
	// bound to this test's own local apiserver, never a client-provided host.
	l := &lab{gateway: endpoint, sessions: make(map[net.Conn]struct{}), log: log.New(io.Discard, "", 0)}
	l.mode.Store("normal")
	ctx, cancel := context.WithCancel(t.Context())
	t.Cleanup(func() { cancel(); listener.Close(); l.killSSH() })
	go func() {
		for {
			conn, err := listener.Accept()
			if err != nil {
				return
			}
			go l.accept(ctx, conn, config)
		}
	}()
	p["ssh"] = true
	p["host"] = "127.0.0.1"
	p["user"] = "lab"
	p["port"] = strconv.Itoa(port)
	p["sshConfig"] = "/dev/null"
	p["key"] = c.write("ssh-key", private)
	p["sshKnownHosts"] = c.write("hosts", fmt.Appendf(nil, "[127.0.0.1]:%d %s", port, ssh.MarshalAuthorizedKey(host.PublicKey())))
	return l
}

func (c isolatedAPI) run(assets, engine, id string) {
	t := c.t
	etcd, peer, kube := c.listener(), c.listener(), c.listener()
	clientURL, peerURL := "http://"+etcd.Addr().String(), "http://"+peer.Addr().String()
	address := kube.Addr().String()
	defer kube.Close()
	etcd.Close()
	peer.Close()
	c.launch(filepath.Join(assets, "etcd"), "--data-dir="+filepath.Join(c.dir, "data"), "--name=isolated", "--listen-client-urls="+clientURL, "--advertise-client-urls="+clientURL, "--listen-peer-urls="+peerURL, "--initial-advertise-peer-urls="+peerURL, "--initial-cluster=isolated="+peerURL)
	key, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatal(err)
	}
	crt := &x509.Certificate{SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "local integration test"}, NotBefore: time.Now().Add(-time.Minute), NotAfter: time.Now().Add(time.Hour), KeyUsage: x509.KeyUsageCertSign | x509.KeyUsageDigitalSignature | x509.KeyUsageKeyEncipherment, IsCA: true, BasicConstraintsValid: true, ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth}, IPAddresses: []net.IP{net.ParseIP("127.0.0.1")}, DNSNames: []string{apiName}}
	cert, err := x509.CreateCertificate(rand.Reader, crt, crt, &key.PublicKey, key)
	if err != nil {
		t.Fatal(err)
	}
	ca := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: cert})
	certFile := c.write("ca.pem", ca)
	keyFile := c.write("tls.key", pem.EncodeToMemory(&pem.Block{Type: "RSA PRIVATE KEY", Bytes: x509.MarshalPKCS1PrivateKey(key)}))
	token := c.secret()
	auth := c.write("tokens", []byte(token+",local-test,1,system:masters\n"))
	kube.Close()
	c.launch(filepath.Join(assets, "kube-apiserver"), "--bind-address=127.0.0.1", "--advertise-address=127.0.0.1", "--secure-port="+strings.TrimPrefix(address, "127.0.0.1:"), "--etcd-servers="+clientURL, "--token-auth-file="+auth, "--authorization-mode=RBAC", "--anonymous-auth=false", "--service-cluster-ip-range=10.241.0.0/24", "--tls-cert-file="+certFile, "--tls-private-key-file="+keyFile, "--service-account-key-file="+keyFile, "--service-account-signing-key-file="+keyFile, "--service-account-issuer=https://isolated.invalid", "--disable-admission-plugins=ServiceAccount", "--profiling=false")
	roots := x509.NewCertPool()
	roots.AppendCertsFromPEM(ca)
	// The API server delays initial creates on newly established CRDs by up to
	// two seconds while other API servers have a chance to observe the definition.
	httpClient := &http.Client{Transport: &http.Transport{TLSClientConfig: &tls.Config{RootCAs: roots}}, Timeout: 5 * time.Second}
	defer httpClient.CloseIdleConnections()
	request := func(method, path, body string) (int, string) {
		req, _ := http.NewRequestWithContext(t.Context(), method, "https://"+address+path, strings.NewReader(body))
		req.Header.Set("Authorization", "Bearer "+token)
		req.Header.Set("Content-Type", "application/json")
		if method == "PATCH" {
			req.Header.Set("Content-Type", "application/merge-patch+json")
		} else if method == "APPLY" {
			req.Method = "PATCH"
			req.Header.Set("Content-Type", "application/apply-patch+yaml")
		}
		resp, err := httpClient.Do(req)
		if err != nil {
			return 0, err.Error()
		}
		defer resp.Body.Close()
		data, _ := io.ReadAll(resp.Body)
		return resp.StatusCode, string(data)
	}
	start := time.Now()
	for {
		code, body := request("GET", "/readyz", "")
		if code == 200 {
			break
		}
		if time.Since(start) > 10*time.Second {
			t.Fatal("API readiness:", code, body)
		}
		time.Sleep(120 * time.Millisecond)
	}
	_, info := request("GET", "/version", "")
	var v struct{ GitVersion string }
	json.Unmarshal([]byte(info), &v)
	t.Logf("API %s ready after %s, isolated loopback %s", v.GitVersion, time.Since(start).Round(time.Millisecond), address)
	endpoint := "https://" + address
	profile := obj{"id": id, "context": id, "namespace": "default"}
	var gateway *lab
	if id == "ssh" {
		gateway = c.sshProfile(address, profile)
		endpoint = "https://" + apiName + ":6443"
	}
	profile["file"] = c.write("config", fmt.Appendf(nil, `apiVersion: v1
kind: Config
current-context: %s
clusters:
- name: test
  cluster:
    server: %s
    certificate-authority: ca.pem
contexts:
- name: %s
  context: {cluster: test, user: test}
users:
- name: test
  user: {token: "%s"}
`, id, endpoint, id, token))
	session := c.secret()
	socket := filepath.Join(c.dir, "s")
	pipe := c.launch(engine, "--socket", socket)
	fmt.Fprintln(pipe, session)
	conn, err := grpc.NewClient("unix://"+socket, grpc.WithTransportCredentials(insecure.NewCredentials()))
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	rpc := engineClient{EngineClient: pb.NewEngineClient(conn), token: session}
	rpc.call(t, "ping", nil, 5*time.Second)
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	feed := rpc.subscribe(t, ctx, profile)
	check := func(image string) {
		t.Helper()
		e := feed.wait(t, "online", 6*time.Second)
		if image == "" {
			if len(e.Pods) != 0 {
				t.Fatal("expected empty list")
			}
		} else if len(e.Pods) != 1 || e.Pods[0].Name != "watch-"+id || len(e.Pods[0].Images) != 1 || e.Pods[0].Images[0] != image {
			t.Fatal("unexpected snapshot", e.Pods)
		} else {
			row := e.Pods[0]
			rpc.checkDocument(t, profile, "pods", "Pod", row.Namespace, row.Name, row.UID)
			// A Pod that has never been scheduled has no kubelet to contact.
			// Verify a real apiserver error without attempting a container connection.
			if row.Node != "" {
				t.Fatal("unexpected Pod assignment on an isolated control plane")
			}
			noLogs := objectRequest(profile, "pods", row.Namespace, row.Name, row.UID)
			noLogs["container"] = "test"
			rpc.read(t, "podLogs", noLogs, "api")
		}
	}
	check("")
	// The fixture has no kubelet. Register one synthetic Node and status on
	// the local API to exercise the real schema and cluster-scoped requests.
	if rows := rpc.resources(t, profile, "nodes", ""); len(rows) != 0 {
		t.Fatal("expected an empty node list")
	}
	nodeName, spaceName := "worker-"+id, "empty-"+id
	createNode := fmt.Sprintf(`{"apiVersion":"v1","kind":"Node","metadata":{"name":%q,"labels":{"node-role.kubernetes.io/worker":""}},"spec":{"unschedulable":true}}`, nodeName)
	if code, out := request("POST", "/api/v1/nodes", createNode); code != 201 {
		t.Fatalf("register node: %d %s", code, out)
	}
	statusBody := `{"status":{"addresses":[{"type":"InternalIP","address":"10.70.0.5"}],"nodeInfo":{"kubeletVersion":"v1.23.5","osImage":"Fixture Linux"},"conditions":[{"type":"Ready","status":"True","reason":"FixtureReady"}]}}`
	if code, out := request("PATCH", "/api/v1/nodes/"+nodeName+"/status", statusBody); code != 200 {
		t.Fatalf("set node status: %d %s", code, out)
	}
	createNS := fmt.Sprintf(`{"apiVersion":"v1","kind":"Namespace","metadata":{"name":%q}}`, spaceName)
	if code, out := request("POST", "/api/v1/namespaces", createNS); code != 201 {
		t.Fatalf("create empty namespace: %d %s", code, out)
	}
	checkResources := func() {
		t.Helper()
		node := rpc.resources(t, profile, "nodes", "")[nodeName]
		if node.Status != "Ready, SchedulingDisabled" || node.Roles != "worker" || node.IP != "10.70.0.5" || node.OS != "Fixture Linux" || node.Version != "v1.23.5" {
			t.Fatalf("unexpected node for %s: %+v", id, node)
		}
		spaces := rpc.resources(t, profile, "namespaces", "")
		if spaces[spaceName].Status != "Active" || spaces["default"].Status != "Active" {
			t.Fatalf("unexpected namespaces for %s", id)
		}
		t.Log("verified NodeList and NamespaceList via the existing session scoped to default Pods")
	}
	checkResources()
	checkRealCatalog(t, rpc, profile, id, request)
	checkRealPlatform(t, rpc, profile, id, request)
	checkRealCustomResources(t, rpc, profile, id, request)
	checkRealSecrets(t, rpc, profile, id, request)
	checkRealOpaque(t, rpc, profile, request)
	checkApplyRace(t, request)
	checkWorkloadWrites(t, rpc, profile)
	path := "/api/v1/namespaces/default/pods"
	body := fmt.Sprintf(`{"apiVersion":"v1","kind":"Pod","metadata":{"name":"watch-%s"},"spec":{"containers":[{"name":"test","image":"local.invalid/observe:1"}]}}`, id)
	if code, out := request("POST", path, body); code != 201 {
		t.Fatal("POST", code, out)
	}
	check("local.invalid/observe:1")
	path += "/watch-" + id
	if code, out := request("PATCH", path, `{"spec":{"containers":[{"name":"test","image":"local.invalid/observe:2"}]}}`); code != 200 {
		t.Fatal("PATCH", code, out)
	}
	check("local.invalid/observe:2")
	if code, out := request("DELETE", path, `{"gracePeriodSeconds":0}`); code != 200 && code != 202 {
		t.Fatal("DELETE", code, out)
	}
	check("")
	t.Log("verified LIST(empty), WATCH ADDED, MODIFIED(image), DELETED(empty)")
	if gateway != nil {
		gateway.switchMode("ssh-down")
		retry := feed.wait(t, "retrying", 4*time.Second)
		rpc.resources(t, profile, "nodes", "session")
		if retry.Pods != nil {
			t.Fatal("stale rows lost during outage")
		}
		// The isolated control plane stays online. Change its actual state while
		// the tunnel is down; recovery must replace stale rows from a fresh list.
		if code, out := request("POST", "/api/v1/namespaces/default/pods", body); code != 201 {
			t.Fatal("POST during outage", code, out)
		}
		gateway.switchMode("normal")
		check("local.invalid/observe:1")
		checkResources()
		if code, out := request("DELETE", path, `{"gracePeriodSeconds":0}`); code != 200 && code != 202 {
			t.Fatal("DELETE after recovery", code, out)
		}
		check("")
		t.Log("verified SSH loss, disconnected mutation, fresh LIST, resumed WATCH")
	}
	checkRealYAML(t, rpc, profile, request)
	t.Run("edit-masked-deployment", func(t *testing.T) {
		checkRealMaskedDeployment(t, rpc, profile, request)
	})
}
