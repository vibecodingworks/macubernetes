package main

import (
	"encoding/json"
	"io"
	"log"
	"net/http"
	"net/http/httptest"
	"net/url"
	"testing"
	"time"
)

func TestLabPodPages(t *testing.T) {
	l := &lab{start: time.Now(), n: 37, log: log.New(io.Discard, "", 0)}
	type page struct {
		Metadata struct{ ResourceVersion, Continue string }
		Items    []struct {
			Metadata struct{ UID, Namespace string }
		}
	}
	read := func(path, query, token string, want int) page {
		t.Helper()
		r := httptest.NewRequest(http.MethodGet, path+"?"+query+"&continue="+url.QueryEscape(token), nil)
		r.Header.Set("Authorization", "Bearer synthetic-lab-token")
		w := httptest.NewRecorder()
		l.api("direct", w, r)
		var got page
		if w.Code != want || json.Unmarshal(w.Body.Bytes(), &got) != nil {
			t.Fatalf("Pod list HTTP %d, want %d", w.Code, want)
		}
		return got
	}
	const all, scoped = "/api/v1/pods", "/api/v1/namespaces/platform/pods"
	health := read(all, "limit=1", "", 200)
	if len(health.Items) != 1 || health.Metadata.Continue == "" {
		t.Fatalf("limit=1 returned %d rows, continue=%q", len(health.Items), health.Metadata.Continue)
	}
	read(scoped, "limit=1", health.Metadata.Continue, 410)
	for endpoint, count := range map[string]int{all: 37, scoped: 16} {
		var token string
		seen := map[string]bool{}
		for {
			list := read(endpoint, "limit=4", token, 200)
			if len(list.Items) == 0 || len(list.Items) > 4 || list.Metadata.ResourceVersion != health.Metadata.ResourceVersion {
				t.Fatal("empty, oversized or inconsistent page")
			}
			for _, row := range list.Items {
				if seen[row.Metadata.UID] || (endpoint == scoped && row.Metadata.Namespace != "platform") {
					t.Fatal("duplicate or out-of-scope row")
				}
				seen[row.Metadata.UID] = true
			}
			token = list.Metadata.Continue
			if token == "" {
				break
			}
		}
		if len(seen) != count {
			t.Fatalf("got %d rows, want %d", len(seen), count)
		}
	}
	l.workloads.podWrites = map[string]map[int]int{"tunnel": {0: firstWriteVersion + 1}}
	read(all, "limit=1", health.Metadata.Continue, 200)
	l.workloads.podWrites["direct"] = map[int]int{0: firstWriteVersion + 2}
	read(all, "limit=1", health.Metadata.Continue, 410)
}
