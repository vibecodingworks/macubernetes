package main

import (
	"fmt"
	"io"
	"os"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"
	"golang.org/x/crypto/ssh/knownhosts"
)

func TestIsolation(t *testing.T) {
	l, err := setup(t.TempDir(), 20, io.Discard)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		l.close()
		if _, err := os.Stat(l.files.Dir); !os.IsNotExist(err) {
			t.Fatalf("temporary credentials retained: %v", err)
		}
	})
	for _, path := range []string{l.files.Dir, l.files.Kubeconfig, l.files.SSHConfig, l.files.KnownHosts, l.files.Identity, l.files.Mode} {
		fi, err := os.Stat(path)
		if err != nil || fi.Mode().Perm()&0077 != 0 {
			t.Fatal("insecure permissions", path, err)
		}
	}
	key, err := os.ReadFile(l.files.Identity)
	if err != nil {
		t.Fatal(err)
	}
	signer, err := ssh.ParsePrivateKey(key)
	if err != nil {
		t.Fatal(err)
	}
	verify, err := knownhosts.New(l.files.KnownHosts)
	if err != nil {
		t.Fatal(err)
	}
	cfg := &ssh.ClientConfig{User: "lab", HostKeyCallback: verify, Auth: []ssh.AuthMethod{ssh.PublicKeys(signer)}, Timeout: 2 * time.Second}
	addr := fmt.Sprintf("127.0.0.1:%d", l.files.SSHPort)
	client, err := ssh.Dial("tcp", addr, cfg)
	if err != nil {
		t.Fatal(err)
	}
	defer client.Close()
	if _, err := client.NewSession(); err == nil {
		t.Fatal("accepted an SSH session")
	}
	if _, err := client.Listen("tcp", "127.0.0.1:0"); err == nil {
		t.Fatal("accepted remote forwarding")
	}
	for _, dest := range []string{"127.0.0.1:6443", apiName + ":443", "example.invalid:6443"} {
		if _, err := client.Dial("tcp", dest); err == nil {
			t.Fatal("unexpected forwarding to", dest)
		}
	}
	stream, err := client.Dial("tcp", apiName+":6443")
	if err != nil {
		t.Fatal(err)
	}
	stream.Close()
	l.switchMode("ssh-down")
	l.waitSessions(t, 0)
	if l.modeFor("direct") != "normal" {
		t.Fatal("changes must only affect the SSH profile")
	}
}
