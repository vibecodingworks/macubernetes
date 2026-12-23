package main

import (
	"fmt"
	"net/http"
	"sync/atomic"
	"testing"
)

func TestCustomResourceDefinitionRace(t *testing.T) {
	const definitionPath = "/prefix/apis/apiextensions.k8s.io/v1/customresourcedefinitions/widgets.example.invalid"
	const collection = "/prefix/apis/example.invalid/v1/namespaces/development/widgets"
	const object = `{"apiVersion":"example.invalid/v1","kind":"Widget","metadata":{"uid":"object-uid","namespace":"development","name":"sample"},"spec":{"displayName":"stale-content"}}`
	for _, command := range []string{"customResourceList", "customResourceDocument"} {
		t.Run(command, func(t *testing.T) {
			var requested atomic.Bool
			s, p, _ := resourceFixture(t, func(w http.ResponseWriter, r *http.Request) {
				if r.Method != http.MethodGet {
					t.Errorf("unexpected method %s", r.Method)
					w.WriteHeader(http.StatusMethodNotAllowed)
					return
				}
				switch r.URL.Path {
				case definitionPath:
					uid := "definition-uid"
					if requested.Load() {
						uid = "replacement-uid"
					}
					fmt.Fprintf(w, `{"apiVersion":"apiextensions.k8s.io/v1","kind":"CustomResourceDefinition",
						"metadata":{"uid":%q,"name":"widgets.example.invalid"},
						"spec":{"group":"example.invalid","scope":"Namespaced","names":{"plural":"widgets","kind":"Widget"},
						"versions":[{"name":"v2","storage":true,"served":false},{"name":"v1","storage":false,"served":true}]},
						"status":{"conditions":[{"type":"Established","status":"True"}]}}`, uid)
				case collection:
					requested.Store(true)
					fmt.Fprintf(w, `{"kind":"WidgetList","items":[%s]}`, object)
				case collection + "/sample":
					requested.Store(true)
					fmt.Fprint(w, object)
				default:
					t.Errorf("unexpected CRD route %s", r.URL.Path)
					http.NotFound(w, r)
				}
			})
			query := customResourceQuery{Profile: p, CRD: "widgets.example.invalid", CRDUID: "definition-uid", Name: "sample", UID: "object-uid"}
			if command == "customResourceList" {
				var response customResourceListResult
				readRPC(t, s, command, query, &response)
				if response.Stage != "stale" || len(response.Items) != 0 {
					t.Fatalf("list published content from a replaced definition: %+v", response)
				}
			} else {
				var response textResult
				readRPC(t, s, command, query, &response)
				if response.Stage != "stale" || response.Text != "" {
					t.Fatalf("document published content from a replaced definition: %+v", response)
				}
			}
			if !requested.Load() {
				t.Fatal("did not issue custom object GET before rejecting the replaced definition")
			}
		})
	}
}
