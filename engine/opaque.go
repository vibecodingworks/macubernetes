package main

import (
	"bytes"
	"context"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"strings"
	"time"
	"weak"

	"k8s.io/apimachinery/pkg/util/validation"
)

type secretRequest struct {
	Profile         Profile     `json:"profile"`
	Namespace       string      `json:"namespace"`
	Name            string      `json:"name"`
	UID             string      `json:"uid"`
	ResourceVersion string      `json:"resourceVersion"`
	Action          string      `json:"action"`
	Edits           secretEdits `json:"edits"`
	Token           string      `json:"token"`
	Confirmation    string      `json:"confirmation"`
}
type secretEdit struct {
	Key       string  `json:"key"`
	Operation string  `json:"operation"`
	Value     *string `json:"valueBase64"`
}

// Bound the number of edits before allocating a slice for untrusted JSON.
// A 512 KiB payload may be Base64-encoded and include escaped slashes.
type secretEdits []secretEdit

func (edits *secretEdits) UnmarshalJSON(raw []byte) error {
	invalid := errors.New("invalid edits")
	if len(raw) > 2<<20 {
		return invalid
	}
	*edits = nil
	if bytes.Equal(raw, []byte("null")) {
		return nil
	}
	d := json.NewDecoder(bytes.NewReader(raw))
	d.DisallowUnknownFields()
	if tok, err := d.Token(); err != nil || tok != json.Delim('[') {
		return invalid
	}
	for d.More() {
		var edit secretEdit
		if len(*edits) >= 64 || d.Decode(&edit) != nil {
			return invalid
		}
		*edits = append(*edits, edit)
	}
	if tok, err := d.Token(); err != nil || tok != json.Delim(']') {
		return invalid
	}
	return nil
}

type secretResult struct {
	State           string   `json:"state"`
	Stage           string   `json:"stage"`
	Error           string   `json:"error"`
	Hint            string   `json:"hint"`
	Token           string   `json:"token"`
	Expires         int64    `json:"expires"`
	ResourceVersion string   `json:"resourceVersion"`
	Keys            []string `json:"keys"`
	Added           []string `json:"added"`
	Updated         []string `json:"updated"`
	Removed         []string `json:"removed"`
}

func secretResponse(state string) secretResult {
	return secretResult{State: state, Keys: []string{}, Added: []string{}, Updated: []string{}, Removed: []string{}}
}
func secretFailure(bad *problem) secretResult {
	out := secretResponse("error")
	out.Stage, out.Error = bad.stage, bad.message
	return out
}

func secretStale() *problem {
	return blocked("stale", "Secret 已存在、不存在或版本已变化。请刷新并重新选择。")
}
func secretProtected() *problem {
	return blocked("protected", "仅允许管理普通、可变且不受控制器或保护策略管理的 Opaque Secret。")
}

func (q secretRequest) validate(command string) *problem {
	if len(validation.IsDNS1123Label(q.Namespace)) != 0 || len(validation.IsDNS1123Subdomain(q.Name)) != 0 ||
		(q.Profile.Namespace != "" && q.Profile.Namespace != q.Namespace) {
		return blocked("validation", "请检查 Secret 名称与连接允许的命名空间。")
	}
	if strings.HasPrefix(q.Namespace, "kube-") || strings.HasSuffix(q.Namespace, "-system") || q.Namespace == "system" ||
		q.Namespace == "openshift" || strings.HasPrefix(q.Namespace, "openshift-") ||
		strings.HasPrefix(q.Name, "sh.helm.release.") || strings.HasPrefix(q.Name, "default-token-") || strings.HasPrefix(q.Name, "bootstrap-token-") {
		return secretProtected()
	}
	if len(q.Edits) > 64 || len(q.Token) > 64 || len(q.ResourceVersion) > 256 {
		return blocked("validation", "变更过大，单次最多修改 64 个键。")
	}
	if command == "secretKeys" {
		if !extraUID.MatchString(q.UID) || len(q.Edits) != 0 {
			return secretStale()
		}
		return nil
	}
	if command != "checkSecret" && command != "previewSecret" && command != "commitSecret" {
		return blocked("validation", "Secret 操作无效。")
	}
	switch q.Action {
	case "create":
		if q.UID != "" || q.ResourceVersion != "" {
			return secretStale()
		}
	case "edit", "delete":
		if !extraUID.MatchString(q.UID) || q.ResourceVersion == "" {
			return secretStale()
		}
	default:
		return blocked("validation", "请选择新建、编辑或删除。")
	}
	if (command == "checkSecret" || q.Action == "delete") && len(q.Edits) != 0 {
		return blocked("validation", "核对和删除请求不能包含键值。")
	}
	if command != "checkSecret" && q.Action != "delete" && len(q.Edits) == 0 {
		return blocked("validation", "请至少指定一个键。")
	}
	return nil
}

// A receipt contains no Secret, patch, string value, key name or profile.
// Keyed fingerprints bind both the user's edit and the complete expected
// result. A weak reference pins the generation without retaining credentials.
type secretReceipt struct {
	origin                                weak.Pointer[activeClient]
	target, edits, expected, namespaceUID [32]byte
	expires                               time.Time
	spent                                 bool
}

func (s *server) secretDigest(v any) [32]byte {
	raw, _ := json.Marshal(v)
	defer clear(raw)
	mac := hmac.New(sha256.New, []byte(s.token))
	mac.Write(raw)
	var out [32]byte
	copy(out[:], mac.Sum(nil))
	return out
}

func (s *server) secretBinding(q secretRequest) [32]byte {
	return s.secretDigest([]any{q.Profile, q.Namespace, q.Name, q.UID, q.ResourceVersion, q.Action})
}

func (s *server) expireSecret(token string, deadline time.Time) {
	time.AfterFunc(time.Until(deadline), func() {
		s.mu.Lock()
		defer s.mu.Unlock()
		if item, ok := s.secretPlans[token]; ok && item.expires.Equal(deadline) {
			delete(s.secretPlans, token)
		}
	})
}

func (s *server) saveSecret(live *activeClient, q secretRequest, expected, namespaceUID [32]byte, out secretResult) secretResult {
	var nonce [32]byte
	if _, err := rand.Read(nonce[:]); err != nil {
		return secretFailure(blocked("session", "无法建立预览。"))
	}
	token := hex.EncodeToString(nonce[:])
	plan := secretReceipt{origin: weak.Make(live), target: s.secretBinding(q), edits: s.secretDigest(q.Edits), expected: expected, namespaceUID: namespaceUID, expires: time.Now().Add(previewTTL)}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.active[live.profile.ID].live != live || live.lifetime.Err() != nil {
		return secretFailure(streamOffline())
	}
	if s.secretPlans == nil {
		s.secretPlans = make(map[string]secretReceipt)
	}
	for key, p := range s.secretPlans {
		if !time.Now().Before(p.expires) || p.origin.Value() == nil {
			delete(s.secretPlans, key)
		}
	}
	if len(s.secretPlans) >= 256 {
		return secretFailure(blocked("session", "待核对的 Secret 变更过多，请稍后再试。"))
	}
	s.secretPlans[token] = plan
	s.expireSecret(token, plan.expires)
	out.Token, out.Expires = token, plan.expires.Unix()
	return out
}

func (s *server) takeSecret(live *activeClient, q secretRequest, check bool) (secretReceipt, *problem) {
	binding, input := s.secretBinding(q), s.secretDigest(q.Edits)
	s.mu.Lock()
	defer s.mu.Unlock()
	plan, ok := s.secretPlans[q.Token]
	if !ok || !time.Now().Before(plan.expires) || plan.target != binding || plan.spent != check {
		return secretReceipt{}, blocked("stale", "预览或核对凭证已失效，或目标与原操作不符。请先检查实际状态。")
	}
	if plan.origin.Value() != live || live.lifetime.Err() != nil || s.active[live.profile.ID].live != live {
		return secretReceipt{}, streamOffline()
	}
	if check {
		return plan, nil
	}
	if q.Confirmation != q.Namespace+"/"+q.Name {
		return secretReceipt{}, blocked("validation", "请输入准确的 命名空间/名称 进行确认。")
	}
	if !hmac.Equal(input[:], plan.edits[:]) {
		return secretReceipt{}, blocked("stale", "键值变更与预览不符，请重新预览。")
	}
	consumed := plan
	consumed.spent = true
	consumed.expires = time.Now().Add(receiptTTL)
	consumed.edits = [32]byte{}
	s.secretPlans[q.Token] = consumed
	s.expireSecret(q.Token, consumed.expires)
	return plan, nil
}

func (s *server) opaque(parent context.Context, command, payload string) secretResult {
	// Bound simultaneous data-bearing RPCs separately from LIST and WATCH.
	s.mu.Lock()
	if s.secretBusy >= 4 {
		s.mu.Unlock()
		return secretFailure(blocked("session", "Secret 操作繁忙，请稍后再试。"))
	}
	s.secretBusy++
	s.mu.Unlock()
	defer func() { s.mu.Lock(); s.secretBusy--; s.mu.Unlock() }()
	var q secretRequest
	raw := []byte(payload)
	err := json.Unmarshal(raw, &q)
	clear(raw)
	if err != nil {
		return secretFailure(blocked("validation", "Secret 请求格式无效。"))
	}
	if bad := q.validate(command); bad != nil {
		return secretFailure(bad)
	}
	live := s.currentClient(q.Profile)
	if live == nil {
		return secretFailure(streamOffline())
	}
	ctx, cancel := context.WithTimeout(parent, 12*time.Second)
	defer cancel()
	stop := context.AfterFunc(live.lifetime, cancel)
	defer stop()
	path := live.client.base + "/api/v1/namespaces/" + q.Namespace + "/secrets"
	target := secretTarget{q, live, path}
	var plan secretReceipt
	var bad *problem
	commit, check := command == "commitSecret", command == "checkSecret"
	if commit || check {
		plan, bad = s.takeSecret(live, q, check)
		if bad != nil {
			out := secretFailure(bad)
			if check {
				out.State = "unverified"
				out.Hint = "请手动核对原集群，避免重复提交。"
			}
			return out
		}
		if check {
			if q.Action == "create" {
				id, problem := s.activeNamespace(ctx, target)
				if problem == nil && id != plan.namespaceUID {
					problem = namespaceChanged()
				}
				if problem != nil {
					out := secretFailure(problem)
					out.State = "unverified"
					out.Hint = "创建结果仍未确认，请人工核对原命名空间。不要重复提交。"
					return out
				}
			}
			result := s.verifySecret(ctx, target, plan)
			if s.currentClient(q.Profile) != live {
				return secretFailure(streamOffline())
			}
			return result
		}
	}
	var original opaqueObject
	if q.Action != "create" || command == "secretKeys" {
		original, bad = target.get(ctx)
		defer original.wipe()
		if bad != nil {
			if bad.stage == "missing" {
				bad = secretStale()
			}
			return secretFailure(bad)
		}
		if original.Metadata.UID != q.UID || (q.ResourceVersion != "" && original.Metadata.ResourceVersion != q.ResourceVersion) {
			return secretFailure(secretStale())
		}
		if command == "secretKeys" {
			if ctx.Err() != nil || s.currentClient(q.Profile) != live {
				return secretFailure(streamOffline())
			}
			out := secretResponse("loaded")
			out.Keys = original.keys()
			out.ResourceVersion = original.Metadata.ResourceVersion
			return out
		}
	}
	update, bad := target.prepare(original)
	if bad != nil {
		return secretFailure(bad)
	}
	defer update.wipe()
	expected := s.secretDigest(update.desired)
	var namespaceUID [32]byte
	if q.Action == "create" {
		namespaceUID, bad = s.activeNamespace(ctx, target)
		if bad != nil {
			return secretFailure(bad)
		}
		if commit && plan.namespaceUID != namespaceUID {
			return secretFailure(namespaceChanged())
		}
	}
	if commit && (!time.Now().Before(plan.expires) || !hmac.Equal(expected[:], plan.expected[:])) {
		return secretFailure(secretStale())
	}
	if ctx.Err() != nil || live.lifetime.Err() != nil || s.currentClient(q.Profile) != live {
		return secretFailure(streamOffline())
	}
	response, bad := target.send(ctx, update.patch, !commit)
	defer response.wipe()
	if bad == nil && q.Action == "create" {
		current, problem := s.activeNamespace(ctx, target)
		if problem == nil && current != namespaceUID {
			problem = namespaceChanged()
		}
		if problem != nil {
			if !commit {
				return secretFailure(problem)
			}
			out := secretResponse("ambiguous")
			out.Stage = "ambiguous"
			// A successful POST and an expired identity on the subsequent GET
			// are independent. Invalidate the session without implying a failed write.
			if problem.stage == "auth" {
				out.Stage = "auth"
			}
			out.Error = "服务端已接受创建请求，但无法再次确认命名空间身份。请手动核对原命名空间，不要重复提交。"
			out.Hint = problem.message
			return out
		}
	}
	if bad == nil && q.Action != "delete" {
		observed := s.secretDigest(response.state())
		if !hmac.Equal(expected[:], observed[:]) {
			bad = blocked("protected", "服务端返回了预览范围外的变更。")
		}
	}
	if !commit {
		if ctx.Err() != nil || s.currentClient(q.Profile) != live {
			return secretFailure(streamOffline())
		}
		if bad != nil {
			return secretFailure(bad)
		}
		return s.saveSecret(live, q, expected, namespaceUID, update.result)
	}
	if bad != nil {
		if bad.stage != "ambiguous" && bad.stage != "protected" {
			return secretFailure(bad)
		}
		out := secretResponse("ambiguous")
		out.Stage = "ambiguous"
		out.Error = "无法确认 Secret 的实际变更结果。请只读核对，切勿重复提交。"
		return out
	}
	out := secretResponse("committed")
	out.ResourceVersion = response.Metadata.ResourceVersion
	out.Hint = "服务端已接受请求。请刷新列表，确认使用此 Secret 的应用是否需要重新加载。"
	return out
}
