package main

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"maps"
	"os"
	"strings"
	"testing"
	"time"
)

func customQuery(p obj, row catalogRow) obj {
	return obj{"profile": p, "crd": row.Name, "crdUID": row.UID}
}

func customDocumentQuery(q obj, row catalogRow) obj {
	request := maps.Clone(q)
	request["namespace"], request["name"], request["uid"] = row.Namespace, row.Name, row.UID
	return request
}

func customDefinitions(t *testing.T, c engineClient, profile obj) map[string]catalogRow {
	t.Helper()
	definitions := map[string]catalogRow{}
	for _, row := range c.read(t, "catalog", obj{"profile": profile, "resource": "customresourcedefinitions"}, "").Items {
		definitions[row.Name] = row
	}
	return definitions
}

func TestEngineCustomResources(t *testing.T) {
	bin := os.Getenv("KH_ENGINE")
	if bin == "" {
		t.Skip("set KH_ENGINE for CRD instance tests")
	}
	l, err := setup(t.TempDir(), 12, io.Discard)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(l.close)
	c := startEngine(t, bin, l)
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	tunnel := l.tunnelProfile("custom-ssh")
	direct := obj{"id": "custom-direct", "file": l.files.Kubeconfig, "context": "direct-lab"}
	var sshQuery, sshDocument, directQuery obj
	for _, profile := range []obj{tunnel, direct} {
		c.subscribe(t, ctx, profile).wait(t, "online", 8*time.Second)
		definitions := customDefinitions(t, c, profile)
		widgets := customQuery(profile, definitions[fixtureWidgetCRD])
		widgetRows := c.read(t, "customResourceList", widgets, "").Items
		if len(widgetRows) != 3 || widgetRows[0].Namespace != "default" || widgetRows[1].Namespace != "platform" {
			t.Fatal("expected scoped namespaced fixtures", widgetRows)
		}
		document := customDocumentQuery(widgets, widgetRows[1])
		document["apiVersion"] = fixtureCustomAPI
		if doc := c.read(t, "customResourceDocument", document, "").Text; !strings.Contains(doc, "size: 3") || strings.Contains(doc, "[REDACTED]") || !strings.Contains(doc, "accessToken: synthetic-custom-token") {
			t.Fatal("custom YAML differs from the API object")
		}
		if profile["id"] == tunnel["id"] {
			sshQuery, sshDocument = widgets, document
		} else {
			directQuery = widgets
		}
		wrong := maps.Clone(document)
		wrong["uid"] = "replacement"
		c.read(t, "customResourceDocument", wrong, "stale")
		wrong["uid"], wrong["apiVersion"] = document["uid"], "lab.example.invalid/v20"
		c.read(t, "customResourceDocument", wrong, "stale")
		cluster := customQuery(profile, definitions[fixtureReportCRD])
		reports := c.read(t, "customResourceList", cluster, "").Items
		if len(reports) != 1 || reports[0].Namespace != "" {
			t.Fatal("expected cluster-scoped fixture", reports)
		}
		c.read(t, "customResourceDocument", customDocumentQuery(cluster, reports[0]), "")
		cluster["namespace"] = "default"
		c.read(t, "customResourceList", cluster, "config")
	}
	if sshQuery["crdUID"] == directQuery["crdUID"] {
		t.Fatal("two Lab instances used the same definition UID")
	}
	wrong := maps.Clone(directQuery)
	wrong["crdUID"] = sshQuery["crdUID"]
	c.read(t, "customResourceList", wrong, "stale")
	l.setMode(t, "custom-list-forbidden")
	c.read(t, "customResourceList", sshQuery, "rbac")
	c.read(t, "customResourceList", directQuery, "")
	l.setMode(t, "custom-get-forbidden")
	c.read(t, "customResourceDocument", sshDocument, "rbac")
	c.read(t, "customResourceList", sshQuery, "")
	l.setMode(t, "custom-crd-replaced")
	c.read(t, "customResourceList", sshQuery, "stale")
	c.read(t, "customResourceDocument", sshDocument, "stale")
	l.setMode(t, "normal")
	fixed := maps.Clone(tunnel)
	fixed["id"], fixed["namespace"] = "custom-fixed", "platform"
	c.subscribe(t, ctx, fixed).wait(t, "online", 8*time.Second)
	definitions := customDefinitions(t, c, fixed)
	q := customQuery(fixed, definitions[fixtureWidgetCRD])
	rows := c.read(t, "customResourceList", q, "").Items
	if len(rows) != 1 || rows[0].Namespace != "platform" {
		t.Fatal("fixed connection escaped hard namespace", rows)
	}
	c.read(t, "customResourceDocument", customDocumentQuery(q, rows[0]), "")
	q["namespace"] = "default"
	c.read(t, "customResourceList", q, "config")
	q = customQuery(fixed, definitions[fixtureReportCRD])
	c.read(t, "customResourceList", q, "config")
	c.read(t, "document", objectRequest(fixed, "customresourcedefinitions", "", definitions[fixtureWidgetCRD].Name, definitions[fixtureWidgetCRD].UID), "config")
	t.Log("verified custom resource LIST / GET, complete YAML, fixed namespaces, cluster scope, RBAC and stale identities over direct and SSH Lab")
}

func checkRealCustomResources(t *testing.T, c engineClient, fixed obj, id string, request func(string, string, string) (int, string)) {
	t.Helper()
	profile := maps.Clone(fixed)
	profile["id"], profile["namespace"] = id+"-custom", ""
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	c.subscribe(t, ctx, profile).wait(t, "online", 8*time.Second)
	const group = "evidence.example.invalid"
	const definitionsPath = "/apis/apiextensions.k8s.io/v1/customresourcedefinitions"
	const apiVersion = group + "/v1"
	schema := `{"openAPIV3Schema":{"type":"object","properties":{"spec":{"type":"object","properties":{"displayName":{"type":"string"},"accessToken":{"type":"string"}}}}}}`
	createDefinition := func(kind, plural, scope string) (string, catalogRow) {
		t.Helper()
		definitionName := plural + "." + group
		versions := fmt.Sprintf(`[{"name":"v2","served":true,"storage":false,"schema":%[1]s},{"name":"v1","served":true,"storage":true,"schema":%[1]s}]`, schema)
		body := fmt.Sprintf(`{"apiVersion":"apiextensions.k8s.io/v1","kind":"CustomResourceDefinition","metadata":{"name":%q},"spec":{"group":%q,"scope":%q,"names":{"plural":%q,"kind":%q,"listKind":%q},"versions":%s}}`, definitionName, group, scope, plural, kind, kind+"Collection", versions)
		code, out := request("POST", definitionsPath, body)
		if code != 201 {
			t.Fatalf("create %s definition: %d %s", kind, code, out)
		}
		var obj struct{ Metadata catalogRow }
		if json.Unmarshal([]byte(out), &obj) != nil || obj.Metadata.UID == "" {
			t.Fatal("missing new definition UID")
		}
		deadline := time.Now().Add(8 * time.Second)
		for {
			row := customDefinitions(t, c, profile)[definitionName]
			if row.UID == obj.Metadata.UID && row.Status == "Established" {
				return definitionName, row
			}
			if time.Now().After(deadline) {
				t.Fatal("definition did not become Established", definitionName)
			}
			time.Sleep(80 * time.Millisecond)
		}
	}
	widgetName, widget := createDefinition("Widget", "widgets", "Namespaced")
	_, report := createDefinition("Report", "reports", "Cluster")
	createObject := func(path, kind, name string) {
		t.Helper()
		body := fmt.Sprintf(`{"apiVersion":%q,"kind":%q,"metadata":{"name":%q},"spec":{"displayName":"visible-evidence","accessToken":"hidden-evidence"}}`, apiVersion, kind, name)
		if code, out := request("POST", path, body); code != 201 {
			t.Fatalf("create %s: %d %s", kind, code, out)
		}
	}
	defaultWidgets := "/apis/" + apiVersion + "/namespaces/default/widgets"
	otherWidgets := "/apis/" + apiVersion + "/namespaces/empty-" + id + "/widgets"
	createObject(defaultWidgets, "Widget", "first")
	createObject(otherWidgets, "Widget", "second")
	createObject("/apis/"+apiVersion+"/reports", "Report", "nightly")
	q := customQuery(profile, widget)
	rows := c.read(t, "customResourceList", q, "").Items
	if len(rows) != 2 || rows[0].Namespace != "default" || rows[1].Namespace != "empty-"+id {
		t.Fatal("expected two real namespaced Widget instances", rows)
	}
	document := customDocumentQuery(q, rows[0])
	document["apiVersion"] = apiVersion
	doc := c.read(t, "customResourceDocument", document, "")
	if !strings.Contains(doc.Text, "visible-evidence") || !strings.Contains(doc.Text, apiVersion) || !strings.Contains(doc.Text, "accessToken: hidden-evidence") ||
		strings.Contains(doc.Text, "[REDACTED]") {
		t.Fatal("unexpected YAML content or version from real CR")
	}
	qScoped := customQuery(fixed, widget)
	if scoped := c.read(t, "customResourceList", qScoped, "").Items; len(scoped) != 1 || scoped[0] != rows[0] {
		t.Fatal("real namespaced instance list escaped hard profile namespace", scoped)
	}
	reports := c.read(t, "customResourceList", customQuery(profile, report), "").Items
	if len(reports) != 1 || reports[0].Namespace != "" {
		t.Fatal("expected one real cluster-scoped custom resource", reports)
	}
	c.read(t, "customResourceDocument", customDocumentQuery(customQuery(profile, report), reports[0]), "")
	c.read(t, "customResourceList", customQuery(fixed, report), "config")
	checkCustomReadRBAC(t, c, profile, widget, rows[0], request)
	if code, out := request("DELETE", defaultWidgets+"/first", "{}"); code != 200 {
		t.Fatalf("delete original custom object: %d %s", code, out)
	}
	createObject(defaultWidgets, "Widget", "first")
	c.read(t, "customResourceDocument", document, "stale")
	if code, out := request("DELETE", definitionsPath+"/"+widgetName, "{}"); code != 200 && code != 202 {
		t.Fatalf("delete original definition: %d %s", code, out)
	}
	deadline := time.Now().Add(8 * time.Second)
	for {
		if code, _ := request("GET", definitionsPath+"/"+widgetName, ""); code == 404 {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("original definition was not removed")
		}
		time.Sleep(80 * time.Millisecond)
	}
	_, replacement := createDefinition("Widget", "widgets", "Namespaced")
	if replacement.UID == widget.UID {
		t.Fatal("fixture did not replace the definition")
	}
	c.read(t, "customResourceList", q, "stale")
	c.read(t, "customResourceDocument", document, "stale")
	t.Log("verified real CRD established definitions, served storage version, custom list kind, namespace scope, complete YAML and stale object / definition UIDs")
}

func checkCustomReadRBAC(t *testing.T, c engineClient, profile obj, definition, row catalogRow, request func(string, string, string) (int, string)) {
	t.Helper()
	const rbac = "/apis/rbac.authorization.k8s.io/v1"
	for endpoint, body := range map[string]string{
		rbac + "/clusterroles":             `{"apiVersion":"rbac.authorization.k8s.io/v1","kind":"ClusterRole","metadata":{"name":"custom-fixture-observer"},"rules":[{"apiGroups":[""],"resources":["pods"],"verbs":["get","list","watch"]},{"apiGroups":["apiextensions.k8s.io"],"resources":["customresourcedefinitions"],"verbs":["get","list"]}]}`,
		rbac + "/namespaces/default/roles": `{"apiVersion":"rbac.authorization.k8s.io/v1","kind":"Role","metadata":{"name":"custom-fixture-observer"},"rules":[{"apiGroups":["evidence.example.invalid"],"resources":["widgets"],"verbs":["list"]}]}`,
	} {
		if code, out := request("POST", endpoint, body); code != 201 {
			t.Fatalf("create isolated CRD observer role: %d %s", code, out)
		}
	}
	for endpoint, body := range map[string]string{
		rbac + "/clusterrolebindings":             `{"apiVersion":"rbac.authorization.k8s.io/v1","kind":"ClusterRoleBinding","metadata":{"name":"custom-fixture-observer"},"roleRef":{"apiGroup":"rbac.authorization.k8s.io","kind":"ClusterRole","name":"custom-fixture-observer"},"subjects":[{"kind":"User","name":"custom-fixture-observer"}]}`,
		rbac + "/namespaces/default/rolebindings": `{"apiVersion":"rbac.authorization.k8s.io/v1","kind":"RoleBinding","metadata":{"name":"custom-fixture-observer"},"roleRef":{"apiGroup":"rbac.authorization.k8s.io","kind":"Role","name":"custom-fixture-observer"},"subjects":[{"kind":"User","name":"custom-fixture-observer"}]}`,
	} {
		if code, out := request("POST", endpoint, body); code != 201 {
			t.Fatalf("bind isolated CRD observer: %d %s", code, out)
		}
	}
	file := profile["file"].(string)
	data, err := os.ReadFile(file)
	if err != nil {
		t.Fatal(err)
	}
	config := strings.Replace(string(data), "user: {token: ", "user: {as: custom-fixture-observer, token: ", 1)
	if config == string(data) {
		t.Fatal("could not specify the isolated observer identity")
	}
	limited := maps.Clone(profile)
	limited["id"], limited["file"] = profile["id"].(string)+"-rbac", file+"-rbac"
	if err = os.WriteFile(limited["file"].(string), []byte(config), 0600); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	c.subscribe(t, ctx, limited).wait(t, "online", 8*time.Second)
	query := customQuery(limited, definition)
	c.read(t, "customResourceList", query, "rbac")
	query["namespace"] = "default"
	if scoped := c.read(t, "customResourceList", query, "").Items; len(scoped) != 1 || scoped[0] != row {
		t.Fatal("namespace-specific list permission did not yield the eligible custom resource")
	}
	c.read(t, "customResourceDocument", customDocumentQuery(query, row), "rbac")
	t.Log("verified real API RBAC denies cluster-wide list and object GET while permitting namespaced list")
}
