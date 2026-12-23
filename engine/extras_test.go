package main

import (
	"encoding/json"
	"fmt"
	"net/http"
	"slices"
	"strings"
	"sync/atomic"
	"testing"
)

const (
	extraEndpoint     = "/prefix/api/v1/namespaces/development/secrets"
	extraPageTemplate = `{"kind":"PartialObjectMetadataList","apiVersion":"meta.k8s.io/v1","metadata":{"resourceVersion":"23","continue":%q},"items":[%s]}`
	extraTestItem     = `{"metadata":{"name":"demo","namespace":"development","uid":"id-1","annotations":{"description":"hidden-canary"}}}`
	extraTestObject   = `{"apiVersion":"v1","kind":"Secret","metadata":{"name":"demo","namespace":"development","uid":"id-1","resourceVersion":"23"},"type":"Opaque","data":{"sample.bin":"AP8=","example":"c2FtcGxl"}}`
)

func runExtra(t *testing.T, s *server, cmd string, q extraQuery) extraResult {
	t.Helper()
	input, err := json.Marshal(q)
	if err != nil {
		t.Fatal(err)
	}
	result := s.extras(t.Context(), cmd, string(input))
	output, err := json.Marshal(result)
	if err != nil || result.Items == nil || strings.Contains(string(output), "hidden-canary") {
		t.Fatal("unexpected response shape or metadata leak")
	}
	if (cmd != "revealSecret" || result.Stage != "" || q.KeysOnly) && strings.Contains(string(output), `"values"`) {
		t.Fatal("data only allowed in a successful, explicit reveal")
	}
	if (cmd != "revealSecret" || result.Stage != "" || !q.KeysOnly) &&
		(result.Keys != nil || result.Editable != nil) {
		t.Fatal("key inventory only allowed in a successful key listing")
	}
	return result
}

func TestExtraMetadataPagingAndHelmHistory(t *testing.T) {
	var requests atomic.Int32
	s, p, _ := resourceFixture(t, func(w http.ResponseWriter, r *http.Request) {
		requests.Add(1)
		q := r.URL.Query()
		if r.Method != "GET" || r.URL.Path != extraEndpoint || q.Get("limit") == "" ||
			r.Header.Get("Accept") != "application/json;as=PartialObjectMetadataList;g=meta.k8s.io;v=v1" {
			http.Error(w, "hidden-canary", 400)
			return
		}
		const revision = `{"metadata":{"name":"sh.helm.release.v1.site.v%[1]d","namespace":"development","uid":"release-%[1]d","labels":{"name":"site","version":"%[1]d","owner":"helm","status":%[2]q,"other":"hidden-canary"},"creationTimestamp":"1970-01-01T00:00:03Z"}}`
		switch q.Get("labelSelector") {
		case "owner=helm":
			switch q.Get("continue") {
			case "":
				fmt.Fprintf(w, extraPageTemplate, "a +&=", fmt.Sprintf(revision, 2, "superseded")+","+extraTestItem)
			case "a +&=":
				fmt.Fprintf(w, extraPageTemplate, "", fmt.Sprintf(revision, 10, "deployed")+","+fmt.Sprintf(revision, 1, "hidden-canary"))
			default:
				http.Error(w, "unexpected continuation", 400)
			}
		case "":
			fmt.Fprintf(w, extraPageTemplate, "", extraTestItem+","+fmt.Sprintf(revision, 10, "deployed"))
		default:
			http.Error(w, "unexpected selector", 400)
		}
	})
	helm := runExtra(t, s, "helm", extraQuery{Profile: p})
	if helm.Error != "" || len(helm.Items) != 3 || helm.Items[0].Name != "site" || helm.Items[0].Revision != 10 ||
		helm.Items[0].Status != "deployed" || helm.Items[0].Created != 3 || helm.Items[1].Revision != 2 ||
		helm.Items[2].Status != "unknown" {
		t.Fatal("missing filtered or sorted Helm metadata")
	}
	secrets := runExtra(t, s, "secrets", extraQuery{Profile: p})
	if secrets.Error != "" || len(secrets.Items) != 2 || secrets.Items[0].Helm || !secrets.Items[1].Helm ||
		secrets.Items[1].Name != "sh.helm.release.v1.site.v10" || requests.Load() != 3 {
		t.Fatal("unexpected secret list")
	}
}

func TestExtraRefusesDataFallback(t *testing.T) {
	for _, tc := range []struct {
		name, reply, stage string
		code               int
	}{
		{"forbidden", "hidden-canary", "rbac", 403},
		{"unsupported", "hidden-canary", "metadata", 406},
		{"full list", `{"apiVersion":"v1","kind":"SecretList","items":[]}`, "metadata", 200},
		{"content in metadata", fmt.Sprintf(extraPageTemplate, "", `{"data":{"hidden-canary":true},"metadata":{"name":"demo","uid":"id","namespace":"development"}}`), "metadata", 200},
		{"other namespace", fmt.Sprintf(extraPageTemplate, "", strings.Replace(extraTestItem, "development", "prod", 1)), "metadata", 200},
		{"duplicate identity", fmt.Sprintf(extraPageTemplate, "", extraTestItem+","+extraTestItem), "metadata", 200},
		{"trailing object", fmt.Sprintf(extraPageTemplate, "", extraTestItem) + extraTestObject, "metadata", 200},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var calls atomic.Int32
			s, p, _ := resourceFixture(t, func(w http.ResponseWriter, r *http.Request) {
				calls.Add(1)
				w.WriteHeader(tc.code)
				fmt.Fprint(w, tc.reply)
			})
			result := runExtra(t, s, "secrets", extraQuery{Profile: p})
			if result.Stage != tc.stage || len(result.Items) != 0 || calls.Load() != 1 {
				t.Fatal("expected one metadata request without fallback")
			}
		})
	}
}

func TestExtraRevealBoundToSelection(t *testing.T) {
	for _, tc := range []struct {
		name, reply, stage string
		code               int
	}{
		{"confirmed", extraTestObject, "", 200},
		{"get forbidden", "hidden-canary", "rbac", 403},
		{"uid changed", strings.Replace(extraTestObject, "id-1", "id-2", 1), "stale", 200},
		{"wrong namespace", strings.Replace(extraTestObject, "development", "prod", 1), "stale", 200},
		{"wrong name", strings.Replace(extraTestObject, "demo", "other", 1), "stale", 200},
		{"helm", strings.Replace(extraTestObject, "Opaque", "helm.sh/release.v1", 1), "stale", 200},
		{"helm label changed", strings.Replace(extraTestObject, `"resourceVersion":"23"`,
			`"resourceVersion":"23","labels":{"OWNER":"helm"}`, 1), "stale", 200},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var calls atomic.Int32
			s, p, _ := resourceFixture(t, func(w http.ResponseWriter, r *http.Request) {
				n := calls.Add(1)
				if n == 1 && r.URL.Path == extraEndpoint && r.URL.Query().Get("fieldSelector") == "metadata.name=demo" && r.Header.Get("Accept") == metadataAccept {
					fmt.Fprintf(w, extraPageTemplate, "", extraTestItem)
				} else if n == 2 && r.URL.Path == extraEndpoint+"/demo" && r.URL.RawQuery == "" && r.Header.Get("Accept") == "application/json" {
					w.WriteHeader(tc.code)
					fmt.Fprint(w, tc.reply)
				} else {
					http.Error(w, "unexpected request", 400)
				}
			})
			result := runExtra(t, s, "revealSecret", extraQuery{Profile: p, Namespace: "development", Name: "demo", UID: "id-1", Confirm: true})
			if result.Stage != tc.stage || calls.Load() != 2 {
				t.Fatal("expected metadata recheck and one scoped GET")
			}
			if tc.stage == "" && (len(result.Values) != 2 || result.Values[0] != (secretValue{"example", "sample", "UTF-8"}) || result.Values[1] != (secretValue{"sample.bin", "AP8=", "Base64"})) {
				t.Fatal("unexpected synthetic values")
			}
		})
	}
}

func TestExtraRevealIndividualKeys(t *testing.T) {
	example, binary, missing := "example", "sample.bin", "missing"
	for _, tc := range []struct {
		name, body, requestVersion, stage string
		key                               *string
		keys                              []string
		editable                          bool
		values                            []secretValue
	}{
		{name: "keys only", keys: []string{"example", "sample.bin"}, editable: true},
		{name: "empty keys", body: strings.Replace(extraTestObject, `{"sample.bin":"AP8=","example":"c2FtcGxl"}`, `{}`, 1), keys: []string{}, editable: true},
		{name: "immutable keys", body: strings.Replace(extraTestObject, `"type":"Opaque"`, `"type":"Opaque","immutable":true`, 1), keys: []string{"example", "sample.bin"}},
		{name: "non Opaque keys", body: strings.Replace(extraTestObject, `"type":"Opaque"`, `"type":"kubernetes.io/tls"`, 1), keys: []string{"example", "sample.bin"}},
		{name: "only text", key: &example, requestVersion: "23", values: []secretValue{{"example", "sample", "UTF-8"}}},
		{name: "only binary", key: &binary, requestVersion: "23", values: []secretValue{{"sample.bin", "AP8=", "Base64"}}},
		{name: "missing key", key: &missing, requestVersion: "23", stage: "stale"},
		{name: "changed version", key: &example, requestVersion: "22", stage: "stale"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var calls atomic.Int32
			s, p, _ := resourceFixture(t, func(w http.ResponseWriter, r *http.Request) {
				calls.Add(1)
				switch r.URL.Path {
				case extraEndpoint:
					fmt.Fprintf(w, extraPageTemplate, "", extraTestItem)
				case extraEndpoint + "/demo":
					reply := tc.body
					if reply == "" {
						reply = extraTestObject
					}
					fmt.Fprint(w, reply)
				default:
					http.Error(w, "unexpected request", 400)
				}
			})
			q := extraQuery{Profile: p, Name: "demo", UID: "id-1", Confirm: true,
				KeysOnly: tc.keys != nil, Key: tc.key, ResourceVersion: tc.requestVersion}
			result := runExtra(t, s, "revealSecret", q)
			if result.Stage != tc.stage || calls.Load() != 2 || !slices.Equal(result.Keys, tc.keys) ||
				!slices.Equal(result.Values, tc.values) {
				t.Fatal("unexpected key projection or request flow")
			}
			if tc.stage == "" && result.ResourceVersion != "23" || tc.stage != "" && result.ResourceVersion != "" {
				t.Fatal("Secret revision missing or exposed on rejection")
			}
			if q.KeysOnly && (result.Keys == nil || result.Editable == nil || *result.Editable != tc.editable) {
				t.Fatal("missing key inventory or incorrect mutability")
			}
		})
	}
}

func TestExtraRejectsUnconfirmedOrStaleReveal(t *testing.T) {
	var calls atomic.Int32
	s, p, cancel := resourceFixture(t, func(w http.ResponseWriter, r *http.Request) {
		calls.Add(1)
		fmt.Fprintf(w, extraPageTemplate, "", extraTestItem)
	})
	validKey, invalidKey := "example", ""
	for _, q := range []extraQuery{
		{Profile: p, Name: "demo", UID: "id-1"},
		{Profile: p, Namespace: "prod", Name: "demo", UID: "id-1", Confirm: true},
		{Profile: p, Name: "demo", Confirm: true},
		{Profile: p, Name: "../demo", UID: "id-1", Confirm: true},
		{Profile: p, Name: "sh.helm.release.v1.demo.v1", UID: "id-1", Confirm: true},
		{Profile: p, Name: "demo", UID: "id-1", Confirm: true, Key: &invalidKey},
		{Profile: p, Name: "demo", UID: "id-1", Confirm: true, KeysOnly: true, Key: &validKey},
		{Profile: p, Name: "demo", UID: "id-1", Confirm: true, ResourceVersion: "23"},
	} {
		if runExtra(t, s, "revealSecret", q).Stage != "config" || calls.Load() != 0 {
			t.Fatal("invalid reveal reached API")
		}
	}
	q := extraQuery{Profile: p, Name: "demo", UID: "id-2", Confirm: true}
	if runExtra(t, s, "revealSecret", q).Stage != "stale" || calls.Load() != 1 {
		t.Fatal("stale reveal reached GET")
	}
	cancel()
	q.UID = "id-1"
	if runExtra(t, s, "revealSecret", q).Stage != "session" || calls.Load() != 1 {
		t.Fatal("offline reveal reached API")
	}
}
