package main

import (
	"encoding/json"
	"slices"
	"strings"
	"testing"
)

func podStatusRow(t *testing.T, body string) Pod {
	t.Helper()
	var pod podJSON
	if err := json.Unmarshal([]byte(body), &pod); err != nil {
		t.Fatal(err)
	}
	return pod.row()
}

func TestPodContainerStatesFollowSpecAndPreserveShellOrder(t *testing.T) {
	p := podStatusRow(t, `{
		"metadata":{"annotations":{"kubectl.kubernetes.io/default-container":"proxy"}},
		"spec":{"containers":[{"name":"app"},{"name":"pending"},{"name":"proxy"},{"name":"new"},{"name":"monitor"}]},
		"status":{"phase":"Running","conditions":[{"type":"ContainersReady","status":"True"},{"type":"Ready","status":"Unknown"}],
			"containerStatuses":[
				{"name":"proxy","state":{"running":{}}},
				{"name":"app","ready":true,"restartCount":3,"state":{"running":{}},"lastState":{"terminated":{"reason":"OOMKilled"}}},
				{"name":"monitor","ready":true},
				{"name":"pending","state":{"waiting":{}}}
			],
			"initContainerStatuses":[{"restartCount":1,"state":{"terminated":{"reason":"Completed","exitCode":0}}}]
		}
	}`)
	if !slices.Equal(p.ContainerStates, []string{"Ready", "Waiting", "NotReady", "Unknown", "Ready"}) ||
		!slices.Equal(p.ShellContainers, []string{"proxy", "app"}) || p.Ready != "2/5" || p.Restarts != 4 ||
		p.Phase != "Running" || p.RawPhase != "" || p.DisplayReason != "" || p.PodReady == nil || *p.PodReady {
		t.Fatalf("unexpected mixed-container row: %+v", p)
	}
}

func TestPodDisplayReasonIsIndependentOfStreamPhase(t *testing.T) {
	for _, test := range []struct {
		name, status, wantPhase, wantRaw, wantReason, wantState string
	}{
		{"init failure", `"phase":"Pending",
			"initContainerStatuses":[{"state":{"waiting":{"reason":"CrashLoopBackOff"}}}],
			"containerStatuses":[{"name":"app","state":{"waiting":{"reason":"PodInitializing"}}}]`,
			"PodInitializing", "Pending", "Init:CrashLoopBackOff", "PodInitializing"},
		{"nonzero exit", `"phase":"Failed","containerStatuses":[{"name":"app","state":{"terminated":{"exitCode":1}}}]`,
			"Failed", "", "Error", "Error"},
		{"oom", `"phase":"Running","containerStatuses":[{"name":"app","state":{"terminated":{"reason":"OOMKilled","exitCode":137}}}]`,
			"Running", "", "OOMKilled", "OOMKilled"},
		{"specific failure before startup", `"phase":"Pending","containerStatuses":[
			{"name":"app","state":{"waiting":{"reason":"ImagePullBackOff"}}},
			{"name":"proxy","state":{"waiting":{"reason":"ContainerCreating"}}}]`,
			"ContainerCreating", "Pending", "ImagePullBackOff", "ImagePullBackOff"},
		{"already specific", `"phase":"Running","containerStatuses":[{"name":"app","state":{"waiting":{"reason":"CrashLoopBackOff"}}}]`,
			"CrashLoopBackOff", "Running", "", "CrashLoopBackOff"},
		{"evicted", `"phase":"Failed","reason":"Evicted","containerStatuses":[{"name":"app","state":{"terminated":{"reason":"Error","exitCode":1}}}]`,
			"Evicted", "Failed", "", "Error"},
		{"succeeded", `"phase":"Succeeded","containerStatuses":[{"name":"app","state":{"terminated":{"exitCode":0}}}]`,
			"Succeeded", "", "", "Completed"},
	} {
		t.Run(test.name, func(t *testing.T) {
			p := podStatusRow(t, `{"spec":{"containers":[{"name":"app"},{"name":"proxy"}]},"status":{`+test.status+`}}`)
			if p.Phase != test.wantPhase || p.RawPhase != test.wantRaw || p.DisplayReason != test.wantReason ||
				p.PodReady != nil || p.ContainerStates[0] != test.wantState {
				t.Fatalf("unexpected row: %+v", p)
			}
		})
	}
}

func TestPodStatusOnDeletionAndReadinessGates(t *testing.T) {
	p := podStatusRow(t, `{
		"metadata":{"deletionTimestamp":"2026-11-20T15:20:10Z"},
		"spec":{"containers":[{"name":"app"},{"name":"proxy"}]},
		"status":{"phase":"Running","conditions":[{"type":"Ready","status":"True"}],
			"containerStatuses":[{"name":"app","state":{"running":{}}},
				{"name":"proxy","state":{"terminated":{"reason":"Error","message":"private termination text","exitCode":143}}}]}
	}`)
	if p.Phase != "Terminating" || p.RawPhase != "Running" || p.DisplayReason != "" || len(p.ShellContainers) != 0 ||
		p.PodReady == nil || !*p.PodReady {
		t.Fatalf("unexpected terminating row: %+v", p)
	}
	data, err := json.Marshal(p)
	if err != nil || strings.Contains(string(data), "private") {
		t.Fatalf("unsafe row: %s %v", data, err)
	}
	gated := podStatusRow(t, `{"spec":{"containers":[{"name":"app"}]},"status":{"phase":"Running",
		"conditions":[{"type":"Ready","status":"False"}],"containerStatuses":[{"name":"app","ready":true}]}}`)
	data, err = json.Marshal(gated)
	if err != nil || gated.Ready != "1/1" || !strings.Contains(string(data), `"podReady":false`) {
		t.Fatalf("missing readiness gate: %s %v", data, err)
	}
}

func TestPodPendingSchedulingReason(t *testing.T) {
	for _, reason := range []string{"Unschedulable", "SchedulingGated"} {
		p := podStatusRow(t, `{"status":{"phase":"Pending","conditions":[
			{"type":"Ready","status":"False"},
			{"type":"PodScheduled","status":"False","reason":"`+reason+`","message":"private scheduler details"}]}}`)
		data, err := json.Marshal(p)
		if err != nil || strings.Contains(string(data), "private") || p.Phase != "Pending" || p.RawPhase != "" ||
			p.DisplayReason != reason || p.PodReady == nil || *p.PodReady {
			t.Fatalf("unexpected scheduling row: %s %v", data, err)
		}
	}
	for _, test := range []struct{ status, wantPhase, wantReason string }{
		{`"phase":"Running"`, "Running", ""},
		{`"phase":"Pending","reason":"Evicted"`, "Evicted", ""},
		{`"phase":"Pending","containerStatuses":[{"name":"app","state":{"waiting":{"reason":"ImagePullBackOff"}}}]`, "ImagePullBackOff", ""},
		{`"phase":"Pending","initContainerStatuses":[{"state":{"waiting":{"reason":"CrashLoopBackOff"}}}]`, "Pending", "Init:CrashLoopBackOff"},
	} {
		p := podStatusRow(t, `{"spec":{"containers":[{"name":"app"}]},"status":{`+test.status+`,
			"conditions":[{"type":"PodScheduled","status":"False","reason":"Unschedulable"}]}}`)
		if p.Phase != test.wantPhase || p.DisplayReason != test.wantReason {
			t.Fatalf("scheduling reason overrode a more specific status: %+v", p)
		}
	}
	p := podStatusRow(t, `{"status":{"phase":"Pending","conditions":[
		{"type":"PodScheduled","status":"Unknown","reason":"Unschedulable"},
		{"type":"ContainersReady","status":"False","reason":"SchedulingGated"}]}}`)
	if p.DisplayReason != "" {
		t.Fatalf("unexpected scheduler warning: %+v", p)
	}
}
