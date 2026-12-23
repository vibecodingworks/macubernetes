package main

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"strings"
	"sync"
	"testing"
	"time"

	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/streaming/pkg/httpstream"
	"k8s.io/streaming/pkg/httpstream/spdy"
	"k8s.io/utils/ptr"
)

func TestNodeShellRejectsUnboundTargets(t *testing.T) {
	for _, tc := range []struct {
		name, ns, uid, os, stage string
	}{
		{name: "namespace escape", ns: "other", uid: "original", os: "linux", stage: "config"},
		{name: "replacement node", uid: "stale", os: "linux", stage: "stale"},
		{name: "Windows", uid: "original", os: "windows", stage: "config"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			s, profile, _ := resourceFixture(t, func(w http.ResponseWriter, r *http.Request) {
				if r.Method != http.MethodGet || r.URL.Path != "/prefix/api/v1/nodes/worker" {
					t.Errorf("unexpected request %s %s", r.Method, r.URL.Path)
					http.NotFound(w, r)
					return
				}
				fmt.Fprintf(w, `{"kind":"Node","metadata":{"name":"worker","uid":"original"},"status":{"nodeInfo":{"operatingSystem":%q}}}`, tc.os)
			})
			q := streamRequest{Profile: profile, StreamID: "node", Namespace: tc.ns, Name: "worker", UID: tc.uid}
			bad := s.runNodeShell(t.Context(), q, func(e streamEvent) bool {
				t.Errorf("unexpected event %+v", e)
				return false
			})
			if bad == nil || bad.stage != tc.stage {
				t.Fatalf("got %+v, want %s", bad, tc.stage)
			}
		})
	}
}

func TestNodeShellCleanup(t *testing.T) {
	for _, tc := range []struct {
		name, stage     string
		createStatus    int
		disconnect      bool
		replaceOnDelete bool
		exitNormally    bool
		delete, exec    int
	}{
		{name: "admission", createStatus: http.StatusForbidden, stage: "rbac"},
		{name: "lost create response", createStatus: http.StatusInternalServerError, stage: "api", delete: 1},
		{name: "exec forbidden", createStatus: http.StatusCreated, stage: "rbac", delete: 1, exec: 1},
		{name: "disconnect before running", createStatus: http.StatusCreated, stage: "session", disconnect: true, delete: 1},
		{name: "replacement survives", createStatus: http.StatusCreated, stage: "rbac", replaceOnDelete: true, delete: 1, exec: 1},
		{name: "logout survives own delete event", createStatus: http.StatusCreated, exitNormally: true, delete: 1, exec: 1},
	} {
		t.Run(tc.name, func(t *testing.T) {
			const collection = "/prefix/api/v1/namespaces/development/pods"
			var mu sync.Mutex
			var pod corev1.Pod
			var creates, deletes, execs int
			startup := make(chan struct{})
			var onDelete func(Pod)
			s, profile, disconnect := resourceFixture(t, func(w http.ResponseWriter, r *http.Request) {
				if r.Method == http.MethodGet && r.URL.Path == "/prefix/api/v1/nodes/worker" {
					fmt.Fprint(w, `{"kind":"Node","metadata":{"name":"worker","uid":"original","labels":{"kubernetes.io/os":"linux"}}}`)
					return
				}
				mu.Lock()
				defer mu.Unlock()
				switch {
				case r.Method == http.MethodPost && r.URL.Path == collection:
					creates++
					if err := json.NewDecoder(r.Body).Decode(&pod); err != nil {
						t.Errorf("invalid create body: %v", err)
						w.WriteHeader(http.StatusBadRequest)
						return
					}
					if pod.Namespace != "development" || !strings.HasPrefix(pod.Name, "macubernetes-node-shell-") ||
						pod.Annotations[nodeShellAnnotation] == "" || pod.Spec.NodeName != "worker" ||
						ptr.Deref(pod.Spec.AutomountServiceAccountToken, true) || !pod.Spec.HostPID ||
						ptr.Deref(pod.Spec.ActiveDeadlineSeconds, 0) != nodeShellMaxSeconds ||
						pod.Spec.Containers[0].Image != nodeShellImage {
						t.Errorf("unexpected Pod manifest: %+v", pod)
					}
					pod.UID = "created"
					if !tc.disconnect {
						pod.Status.Phase = corev1.PodRunning
						pod.Status.ContainerStatuses = []corev1.ContainerStatus{{
							Name: nodeShellContainer, State: corev1.ContainerState{Running: &corev1.ContainerStateRunning{}},
						}}
					}
					w.WriteHeader(tc.createStatus)
					if tc.createStatus == http.StatusCreated {
						json.NewEncoder(w).Encode(pod)
					}
				case r.Method == http.MethodGet && r.URL.Path == collection+"/"+pod.Name:
					if tc.disconnect {
						select {
						case <-startup:
						default:
							close(startup)
						}
					}
					json.NewEncoder(w).Encode(pod)
				case r.Method == http.MethodPost && r.URL.Path == collection+"/"+pod.Name+"/exec":
					execs++
					cmd := r.URL.Query()["command"]
					if len(cmd) < 14 || cmd[0] != "/bin/busybox" || cmd[1] != "nsenter" ||
						!strings.Contains(strings.Join(cmd, " "), "-m -u -i -n -r -w -- /bin/sh") ||
						r.URL.Query().Get("container") != nodeShellContainer {
						t.Errorf("unexpected exec: %s", r.URL.RawQuery)
					}
					if tc.exitNormally {
						// The upgraded connection coexists with object reads.
						mu.Unlock()
						serveNodeShellExit(t, w, r)
						mu.Lock()
					} else {
						w.WriteHeader(http.StatusForbidden)
					}
				case r.Method == http.MethodDelete && r.URL.Path == collection+"/"+pod.Name:
					deletes++
					var opts metav1.DeleteOptions
					if json.NewDecoder(r.Body).Decode(&opts) != nil || opts.Preconditions == nil ||
						ptr.Deref(opts.Preconditions.UID, "") != "created" {
						t.Errorf("unsafe cleanup: %+v", opts)
						w.WriteHeader(http.StatusBadRequest)
						return
					}
					if tc.replaceOnDelete {
						pod.UID = "replacement"
						w.WriteHeader(http.StatusConflict)
					} else {
						if onDelete != nil {
							onDelete(Pod{UID: string(pod.UID), Namespace: pod.Namespace, Name: pod.Name})
						}
						w.WriteHeader(http.StatusOK)
					}
				default:
					t.Errorf("unexpected request %s %s", r.Method, r.URL.Path)
					http.NotFound(w, r)
				}
			})
			ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
			defer cancel()
			if tc.disconnect {
				go func() {
					select {
					case <-startup:
						disconnect()
					case <-ctx.Done():
					}
				}()
			}
			live := s.currentClient(profile)
			q := streamRequest{Profile: profile, StreamID: "node", Name: "worker", UID: "original"}
			if tc.exitNormally {
				mu.Lock()
				onDelete = func(pod Pod) { s.podChanged(live, pod, true) }
				mu.Unlock()
			}
			var ready bool
			bad := s.runNodeShell(ctx, q, func(e streamEvent) bool {
				if tc.exitNormally && e.State == "ready" && !ready {
					ready = true
					if reply := s.control("terminalInput", streamControl{StreamID: q.StreamID, Text: "exit\n"}); reply.State != "ok" {
						t.Errorf("stdin rejected: %+v", reply)
					}
					return true
				}
				t.Errorf("unexpected event %+v", e)
				return false
			})
			if tc.exitNormally && (bad != nil || !ready) || !tc.exitNormally && (bad == nil || bad.stage != tc.stage) {
				t.Fatalf("got %+v, want %s", bad, tc.stage)
			}
			live.nodeShells.Wait()
			mu.Lock()
			defer mu.Unlock()
			if creates != 1 || deletes != tc.delete || execs != tc.exec || tc.replaceOnDelete && pod.UID != "replacement" {
				t.Fatalf("created=%d deleted=%d exec=%d uid=%s", creates, deletes, execs, pod.UID)
			}
		})
	}
}

func serveNodeShellExit(t *testing.T, w http.ResponseWriter, r *http.Request) {
	t.Helper()
	if _, err := httpstream.Handshake(r, w, []string{"v4.channel.k8s.io"}); err != nil {
		t.Error(err)
		return
	}
	type incoming struct {
		stream httpstream.Stream
		ack    <-chan struct{}
	}
	streams := make(chan incoming, 4)
	conn := spdy.NewResponseUpgrader().UpgradeResponse(w, r, func(s httpstream.Stream, ack <-chan struct{}) error {
		streams <- incoming{s, ack}
		return nil
	})
	if conn == nil {
		t.Error("failed to upgrade test exec")
		return
	}
	defer conn.Close()
	conn.SetIdleTimeout(5 * time.Second)
	channels := map[string]httpstream.Stream{}
	for range 4 {
		select {
		case <-conn.CloseChan():
			return
		case s := <-streams:
			select {
			case <-conn.CloseChan():
				return
			case <-s.ack:
			}
			channels[s.stream.Headers().Get("streamType")] = s.stream
		}
	}
	if _, err := io.WriteString(channels["stdout"], shellReadyMarker+"\n"); err != nil {
		t.Error(err)
		return
	}
	var input [5]byte
	var size terminalSize
	if _, err := io.ReadFull(channels["stdin"], input[:]); err != nil || string(input[:]) != "exit\n" ||
		json.NewDecoder(channels["resize"]).Decode(&size) != nil || size != (terminalSize{80, 24}) {
		t.Errorf("unexpected PTY input %q or resize %+v: %v", input, size, err)
		return
	}
	channels["stdout"].Close()
	io.WriteString(channels["error"], `{"status":"Success"}`)
	channels["error"].Close()
	<-conn.CloseChan()
}
