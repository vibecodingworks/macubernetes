package main

import (
	"fmt"
	"net/http"
	"strings"
	"time"
)

const (
	fixtureWidgetCRD = "widgets.lab.example.invalid"
	fixtureReportCRD = "reports.lab.example.invalid"
	fixtureCustomAPI = "lab.example.invalid/v1"
)

func (l *lab) customResources(id, path string, watch bool, send func(any), status func(int, string)) bool {
	tail, ok := strings.CutPrefix(path, "/apis/"+fixtureCustomAPI+"/")
	if !ok {
		return false
	}
	parts := strings.Split(tail, "/")
	ns := ""
	if len(parts) >= 3 && parts[0] == "namespaces" {
		ns = parts[1]
		parts = parts[2:]
	}
	if len(parts) > 2 || (parts[0] != "widgets" && parts[0] != "reports") {
		return false
	}
	resource := parts[0]
	name := ""
	if len(parts) == 2 {
		name = parts[1]
	}
	kind := "Widget"
	if resource == "reports" {
		kind = "Report"
	}
	if watch || (resource == "reports" && ns != "") || (resource == "widgets" && name != "" && ns == "") {
		status(http.StatusNotFound, "NotFound")
		return true
	}
	mode := l.modeFor(id)
	if (name == "" && mode == "custom-list-forbidden") || (name != "" && mode == "custom-get-forbidden") {
		status(http.StatusForbidden, "Forbidden")
		return true
	}
	items := []obj{}
	if resource == "reports" {
		items = append(items, l.customFixture(id, kind, "", "nightly-"+id))
	} else {
		for i, namespace := range []string{"default", "platform", "sandbox"} {
			if ns == "" || ns == namespace {
				items = append(items, l.customFixture(id, kind, namespace, fmt.Sprintf("widget-%s-%d", id, i+1)))
			}
		}
	}
	if name == "" {
		send(obj{"apiVersion": fixtureCustomAPI, "kind": kind + "List", "metadata": obj{"resourceVersion": "1"}, "items": items})
		return true
	}
	for _, item := range items {
		if item["metadata"].(obj)["name"] == name {
			send(item)
			return true
		}
	}
	status(http.StatusNotFound, "NotFound")
	return true
}

func (l *lab) customFixture(id, kind, ns, name string) obj {
	meta := obj{
		"uid": id + "-" + name, "name": name,
		"creationTimestamp": l.start.Add(-6 * time.Hour).Format(time.RFC3339),
	}
	if ns != "" {
		meta["namespace"] = ns
	}
	return obj{
		"apiVersion": fixtureCustomAPI, "kind": kind, "metadata": meta,
		"spec": obj{"size": 3, "displayName": "Lab " + kind, "accessToken": "synthetic-custom-token"},
	}
}
