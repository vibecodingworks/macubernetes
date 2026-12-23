package main

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/url"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"k8s.io/apimachinery/pkg/util/validation"
)

const (
	// Intentionally no ordinary JSON fallback. A full SecretList is never a
	// suitable response to a metadata request, even if the server ignores Accept.
	metadataAccept   = "application/json;as=PartialObjectMetadataList;g=meta.k8s.io;v=v1"
	helmSecretPrefix = "sh.helm.release.v1."
)

type extraQuery struct {
	Profile                               Profile
	Namespace, Name, UID, ResourceVersion string
	Confirm, KeysOnly                     bool
	Key                                   *string `json:"key,omitempty"`
}

type extraResult struct {
	Items           []extraItem   `json:"items"`
	Values          []secretValue `json:"values,omitempty"`
	Keys            []string      `json:"keys,omitzero"`
	ResourceVersion string        `json:"resourceVersion,omitempty"`
	Editable        *bool         `json:"editable,omitempty"`
	Error           string        `json:"error"`
	Stage           string        `json:"stage"`
}

type extraItem struct {
	Name      string `json:"name"`
	Namespace string `json:"namespace"`
	UID       string `json:"uid"`
	Created   int64  `json:"created"`
	Status    string `json:"status"`
	Revision  int    `json:"revision"`
	Helm      bool   `json:"helm"`
}

type secretValue struct {
	Key      string `json:"key"`
	Value    string `json:"value"`
	Encoding string `json:"encoding"`
}

// Do not retain annotations or arbitrary labels. Helm identity and numeric
// revision are checked against the storage object's name before publication.
type extraMeta struct {
	Name, Namespace, UID string
	CreationTimestamp    time.Time
	Labels               struct{ Owner, Name, Version, Status string }
}

func (m extraMeta) helmOwned() bool {
	return m.Labels.Owner == "helm" || strings.HasPrefix(m.Name, helmSecretPrefix)
}

func (m extraMeta) item(helm bool) (extraItem, bool) {
	out := extraItem{Name: m.Name, Namespace: m.Namespace, UID: m.UID, Helm: m.helmOwned()}
	if !m.CreationTimestamp.IsZero() {
		out.Created = m.CreationTimestamp.Unix()
	}
	if !helm {
		return out, true
	}
	l := m.Labels
	version, err := strconv.Atoi(l.Version)
	if l.Owner != "helm" || len(l.Name) > 53 || len(validation.IsDNS1123Subdomain(l.Name)) != 0 ||
		err != nil || version < 1 || version > 2147483647 || strconv.Itoa(version) != l.Version ||
		m.Name != helmSecretPrefix+l.Name+".v"+l.Version {
		return extraItem{}, false
	}
	out.Name, out.Revision = l.Name, version
	switch l.Status {
	case "deployed", "uninstalled", "superseded", "failed", "uninstalling", "pending-install", "pending-upgrade", "pending-rollback":
		out.Status = l.Status
	default:
		out.Status = "unknown"
	}
	return out, true
}

type rejectSecretData struct{}

func (*rejectSecretData) UnmarshalJSON([]byte) error { return errors.New("expected metadata only") }

type extraPage struct {
	APIVersion, Kind string
	Data, StringData rejectSecretData
	Metadata         struct{ ResourceVersion, Continue string }
	Items            []struct {
		APIVersion, Kind string
		Data, StringData rejectSecretData
		Metadata         extraMeta
	}
}

var extraUID = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$`)

func extrasFailure(bad *problem) extraResult {
	return extraResult{Items: []extraItem{}, Stage: bad.stage, Error: bad.message}
}

// Only the authenticated engine dispatcher may enter this path. All work
// uses the existing, profile-bound session transport, including its tunnel.
func (s *server) extras(ctx context.Context, command, payload string) extraResult {
	var q extraQuery
	invalid := blocked("config", "资源请求无效或超出了此连接的命名空间范围。")
	if json.Unmarshal([]byte(payload), &q) != nil {
		return extrasFailure(invalid)
	}
	if q.Namespace == "" {
		q.Namespace = q.Profile.Namespace
	}
	if (q.Profile.Namespace != "" && q.Profile.Namespace != q.Namespace) ||
		(q.Namespace != "" && len(validation.IsDNS1123Label(q.Namespace)) != 0) {
		return extrasFailure(invalid)
	}
	switch command {
	case "helm", "secrets":
		if q.Name != "" || q.UID != "" || q.Confirm || q.KeysOnly || q.Key != nil || q.ResourceVersion != "" {
			return extrasFailure(invalid)
		}
	case "revealSecret":
		if !q.Confirm || q.Namespace == "" || !extraUID.MatchString(q.UID) ||
			len(validation.IsDNS1123Subdomain(q.Name)) != 0 || strings.HasPrefix(q.Name, helmSecretPrefix) {
			return extrasFailure(blocked("config", "请选择指定命名空间内的普通 Secret，并明确确认显示。"))
		}
		if (q.Key != nil && (q.KeysOnly || len(validation.IsConfigMapKey(*q.Key)) != 0)) ||
			(q.ResourceVersion != "" && (q.Key == nil || len(q.ResourceVersion) > 256)) {
			return extrasFailure(blocked("config", "请选择有效的 Secret 键。"))
		}
		var cancel context.CancelFunc
		ctx, cancel = context.WithTimeout(ctx, 5*time.Second)
		defer cancel()
	default:
		return extrasFailure(invalid)
	}
	answer, bad := readOnline(ctx, s, q.Profile, func(ctx context.Context, k *kube) (extraResult, *problem) {
		endpoint := k.base + "/api/v1"
		if q.Namespace != "" {
			endpoint += "/namespaces/" + q.Namespace
		}
		endpoint += "/secrets"
		rows, bad := q.metadata(ctx, k, endpoint, command == "helm")
		if bad != nil {
			return extraResult{}, bad
		}
		if command != "revealSecret" {
			return extraResult{Items: rows}, nil
		}
		// Recheck list authorization, namespace, UID and Helm ownership before
		// issuing the one explicitly requested data-bearing GET.
		for _, row := range rows {
			if row.Name == q.Name && row.Namespace == q.Namespace && row.UID == q.UID && !row.Helm {
				return q.reveal(ctx, k, endpoint+"/"+q.Name)
			}
		}
		return extraResult{}, blocked("stale", "Secret 已变更或不可读取，请先刷新列表。")
	})
	if bad != nil {
		return extrasFailure(bad)
	}
	return answer
}

func extraStatus(code int) *problem {
	switch code {
	case http.StatusForbidden:
		return blocked("rbac", "当前身份无权列出 Secret 元数据（403，list secrets）。")
	case http.StatusNotAcceptable, http.StatusUnsupportedMediaType:
		return blocked("metadata", "集群不支持仅返回元数据。为保护敏感内容，已停止读取。")
	case http.StatusGone:
		return transient("api", "元数据分页已过期，请刷新。")
	default:
		return statusIssue(code)
	}
}

func decodeExtra(body io.ReadCloser, limit int64, output any) bool {
	defer body.Close()
	reader := &io.LimitedReader{R: body, N: limit + 1}
	d := json.NewDecoder(reader)
	return d.Decode(output) == nil && d.Decode(&struct{}{}) == io.EOF && reader.N > 0
}

func (q extraQuery) metadata(ctx context.Context, k *kube, endpoint string, helm bool) ([]extraItem, *problem) {
	params := url.Values{"limit": {"250"}}
	if helm {
		params.Set("labelSelector", "owner=helm")
	}
	if q.Name != "" {
		params.Set("fieldSelector", "metadata.name="+q.Name)
	}
	rows := make([]extraItem, 0)
	seen := map[string]bool{}
	names := map[string]bool{}
	version := ""
	invalid := blocked("metadata", "API 未返回有效的 Secret 元数据列表，已停止读取。")
	for i := 0; i < 100; i++ {
		body, bad := k.getAs(ctx, endpoint+"?"+params.Encode(), metadataAccept, extraStatus)
		if bad != nil {
			return nil, bad
		}
		var page extraPage
		if !decodeExtra(body, 16<<20, &page) || page.Kind != "PartialObjectMetadataList" ||
			page.APIVersion != "meta.k8s.io/v1" || page.Items == nil {
			return nil, invalid
		}
		if i > 0 && version != page.Metadata.ResourceVersion {
			return nil, transient("api", "元数据分页版本不一致，请刷新。")
		}
		version = page.Metadata.ResourceVersion
		if len(seen)+len(page.Items) > 20000 {
			return nil, blocked("api", "元数据超过 20,000 条，请缩小命名空间范围。")
		}
		for _, item := range page.Items {
			m := item.Metadata
			if (item.Kind != "" && item.Kind != "PartialObjectMetadata") ||
				(item.APIVersion != "" && item.APIVersion != "meta.k8s.io/v1") ||
				len(validation.IsDNS1123Label(m.Namespace)) != 0 || (q.Namespace != "" && m.Namespace != q.Namespace) ||
				len(validation.IsDNS1123Subdomain(m.Name)) != 0 || !extraUID.MatchString(m.UID) ||
				seen[m.UID] || names[m.Namespace+"/"+m.Name] {
				return nil, invalid
			}
			seen[m.UID], names[m.Namespace+"/"+m.Name] = true, true
			if row, ok := m.item(helm); ok {
				rows = append(rows, row)
			}
		}
		if page.Metadata.Continue == "" {
			sort.Slice(rows, func(i, j int) bool {
				a, b := rows[i], rows[j]
				if a.Name != b.Name {
					return a.Name < b.Name
				}
				if a.Namespace != b.Namespace {
					return a.Namespace < b.Namespace
				}
				return a.Revision > b.Revision
			})
			return rows, nil
		}
		if params.Get("continue") == page.Metadata.Continue {
			return nil, invalid
		}
		params.Set("continue", page.Metadata.Continue)
	}
	return nil, blocked("api", "元数据分页过多，请缩小命名空间范围。")
}

func (q extraQuery) reveal(ctx context.Context, k *kube, endpoint string) (extraResult, *problem) {
	body, bad := k.getAs(ctx, endpoint, "application/json", readStatus("secrets"))
	if bad != nil {
		return extraResult{}, bad
	}
	var obj opaqueObject
	defer func() { obj.wipe() }()
	if !decodeExtra(body, 4<<20, &obj) || obj.APIVersion != "v1" || obj.Kind != "Secret" {
		return extraResult{}, blocked("api", "Secret 内容无效或超过限制。")
	}
	m := obj.Metadata
	helmOwned := obj.Type == "helm.sh/release.v1"
	for key, value := range m.Labels {
		if value == "helm" && strings.EqualFold(key, "owner") {
			helmOwned = true
			break
		}
	}
	if m.Name != q.Name || m.Namespace != q.Namespace || m.UID != q.UID || helmOwned {
		return extraResult{}, blocked("stale", "Secret 身份不一致或属于 Helm，请刷新列表。")
	}
	if (q.KeysOnly || q.Key != nil) && (m.ResourceVersion == "" || len(m.ResourceVersion) > 256) {
		return extraResult{}, blocked("api", "无法读取 Secret 版本。")
	}
	if q.ResourceVersion != "" && m.ResourceVersion != q.ResourceVersion {
		return extraResult{}, secretStale()
	}
	out := extraResult{Items: []extraItem{}, ResourceVersion: m.ResourceVersion}
	if q.KeysOnly {
		out.Keys = make([]string, 0, len(obj.Data))
	}
	size := 0
	for key, b := range obj.Data {
		size += len(b)
		if size > 1<<20 || len(validation.IsConfigMapKey(key)) != 0 {
			return extraResult{}, blocked("api", "Secret 键名无效或数据超过 1 MiB。")
		}
		if q.KeysOnly {
			out.Keys = append(out.Keys, key)
			continue
		}
		if q.Key != nil && key != *q.Key {
			continue
		}
		value := secretValue{Key: key, Encoding: "UTF-8"}
		if utf8.Valid(b) && !strings.ContainsRune(string(b), '\x00') {
			value.Value = string(b)
		} else {
			value.Encoding = "Base64"
			value.Value = base64.StdEncoding.EncodeToString(b)
		}
		out.Values = append(out.Values, value)
	}
	if q.Key != nil && len(out.Values) == 0 {
		return extraResult{}, secretStale()
	}
	if q.KeysOnly {
		sort.Strings(out.Keys)
		target := secretTarget{secretRequest: secretRequest{Profile: q.Profile, Namespace: q.Namespace, Name: q.Name, UID: q.UID}}
		editable := target.validate("secretKeys") == nil && target.validateObject(obj, false) == nil
		out.Editable = &editable
	}
	sort.Slice(out.Values, func(i, j int) bool { return out.Values[i].Key < out.Values[j].Key })
	return out, nil
}
