package main

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"time"
	"weak"
)

type mutationRequest struct {
	Profile         Profile        `json:"profile"`
	Resource        string         `json:"resource"`
	Namespace       string         `json:"namespace"`
	Name            string         `json:"name"`
	UID             string         `json:"uid"`
	Action          string         `json:"action"`
	FullDocument    bool           `json:"fullDocument"`
	Replicas        *int           `json:"replicas"`
	YAML            string         `json:"yaml"`
	ConfigMapData   map[string]any `json:"configMapData"`
	ResourceVersion string         `json:"resourceVersion"`
	Token           string         `json:"token"`
	Confirmation    string         `json:"confirmation"`
}

type mutationResult struct {
	ReadDenied      bool           `json:"readDenied,omitempty"`
	State           string         `json:"state"`
	Stage           string         `json:"stage"`
	Error           string         `json:"error"`
	Before          string         `json:"before"`
	After           string         `json:"after"`
	ResourceVersion string         `json:"resourceVersion"`
	Token           string         `json:"token"`
	Expires         int64          `json:"expires"`
	Hint            string         `json:"hint"`
	ConfigMap       *configMapData `json:"configMap,omitempty"`
}

const (
	previewTTL       = 2 * time.Minute
	receiptTTL       = 20 * time.Minute
	maxMutationBytes = 512 << 10
)

// Keep only the exact reviewed request in memory. On consumption the client
// and body are discarded. A receipt verifies the reviewed state only in the
// exact connection generation. Reopening a file can change its API identity.
type mutationPlan struct {
	active   *activeClient
	origin   weak.Pointer[activeClient]
	binding  [32]byte
	version  string
	body     []byte
	source   [32]byte
	expected [32]byte
	input    [32]byte
	expires  time.Time
	hint     string
}

func mutationFailure(bad *problem) mutationResult {
	return mutationResult{State: "error", Stage: bad.stage, Error: bad.message}
}

// Do not invalidate an editor just because a write verb was denied.
func mutationReadFailure(bad *problem) mutationResult {
	result := mutationFailure(bad)
	result.ReadDenied = bad.stage == "rbac"
	return result
}
func staleMutation() *problem {
	return blocked("stale", "目标不存在或已变化，请刷新对象并重新预览。")
}
func (q mutationRequest) binding() [32]byte {
	encoded, _ := json.Marshal([]any{q.Profile, q.Resource, q.Namespace, q.Name, q.UID, q.Action, q.FullDocument})
	return sha256.Sum256(encoded)
}
func (q mutationRequest) inputDigest() [32]byte {
	var data []byte
	switch q.Action {
	case "scale":
		data, _ = json.Marshal(q.Replicas)
	case "apply":
		if q.ConfigMapData != nil {
			data, _ = json.Marshal(q.ConfigMapData)
		} else {
			data = []byte(q.YAML)
		}
	}
	return sha256.Sum256(data)
}

func (s *server) savePreview(p mutationPlan) (string, *problem) {
	var nonce [32]byte
	if _, err := rand.Read(nonce[:]); err != nil {
		return "", blocked("session", "无法创建预览令牌。")
	}
	token := hex.EncodeToString(nonce[:])
	s.mu.Lock()
	defer s.mu.Unlock()
	if p.active.lifetime.Err() != nil || s.active[p.active.profile.ID].live != p.active {
		return "", streamOffline()
	}
	if s.mutations == nil {
		s.mutations = make(map[string]mutationPlan)
	}
	// Drop invalid, uncommitted previews on reconnect. Consumed receipts
	// retain only metadata hashes until expiry and cannot authorize writes.
	pending := 0
	for id, old := range s.mutations {
		if time.Now().After(old.expires) || (old.active != nil && old.active.lifetime.Err() != nil) {
			delete(s.mutations, id)
		} else if old.active != nil {
			pending++
		}
	}
	if pending >= 64 || len(s.mutations) >= 512 {
		return "", blocked("session", "待核对的操作较多，请稍后重新预览。")
	}
	s.mutations[token] = p
	// Drop the request and credentials immediately when this generation
	// ends. A consumed receipt has no body or credential-bearing client.
	stop := context.AfterFunc(p.active.lifetime, func() {
		s.mu.Lock()
		if s.mutations[token].active != nil {
			delete(s.mutations, token)
		}
		s.mu.Unlock()
	})
	deadline := p.expires
	time.AfterFunc(time.Until(deadline), func() { stop(); s.expireMutation(token, deadline) })
	return token, nil
}

// The preview timer may already be running when the user confirms. A timer
// can remove only the record whose original expiration it was issued for.
func (s *server) expireMutation(token string, deadline time.Time) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if current, ok := s.mutations[token]; ok && current.expires.Equal(deadline) {
		delete(s.mutations, token)
	}
}

func (s *server) takePreview(live *activeClient, q mutationRequest, check bool) (mutationPlan, *problem) {
	var empty mutationPlan
	binding := q.binding()
	input := q.inputDigest()
	s.mu.Lock()
	defer s.mu.Unlock()
	p, ok := s.mutations[q.Token]
	if !ok || !time.Now().Before(p.expires) || p.binding != binding || (q.ResourceVersion != "" && p.version != q.ResourceVersion) {
		return empty, blocked("stale", "预览已过期或目标与预览不一致，请重新核对。")
	}
	if check {
		if p.active != nil {
			return empty, blocked("config", "此预览还未提交。")
		}
		if p.origin.Value() != live || s.active[live.profile.ID].live != live || live.lifetime.Err() != nil {
			return empty, blocked("session", "原连接已切换，无法确认集群和身份一致。请人工核对原集群上的目标与 UID。")
		}
		return p, nil
	}
	if p.active == nil {
		return empty, blocked("stale", "此预览已使用，请只读核对结果。")
	}
	if p.active != live || live.lifetime.Err() != nil || s.active[live.profile.ID].live != live {
		return empty, streamOffline()
	}
	if q.Confirmation != q.Namespace+"/"+q.Name {
		return empty, blocked("config", "请输入完整的 命名空间/资源名称 进行确认。")
	}
	if (q.Action == "scale" && q.Replicas != nil || q.Action == "apply" && (q.YAML != "" || q.ConfigMapData != nil)) && input != p.input {
		return empty, blocked("stale", "输入已改变，请重新预览。")
	}
	// Atomic single use, even if validation, transport or readback fails.
	receipt := p
	receipt.body = nil
	receipt.active = nil
	receipt.origin = weak.Make(live)
	token, deadline := q.Token, time.Now().Add(receiptTTL)
	receipt.expires = deadline
	s.mutations[token] = receipt
	time.AfterFunc(time.Until(deadline), func() { s.expireMutation(token, deadline) })
	return p, nil
}

func (s *server) mutate(parent context.Context, command string, q mutationRequest) mutationResult {
	if command == "editDocument" {
		q.Action = "apply"
	}
	switch q.Resource {
	case "deployments", "statefulsets", "daemonsets":
	default:
		if !q.mergeEdit() {
			return mutationFailure(blocked("config", "此资源不支持该操作。"))
		}
	}
	if q.Namespace == "" || len(q.YAML) > maxMutationBytes || len(q.Token) > 64 || len(q.ResourceVersion) > 256 {
		return mutationFailure(blocked("config", "请指定命名空间并检查资源信息，YAML 不能超过 512 KiB。"))
	}
	if q.ConfigMapData != nil {
		if q.FullDocument || q.Resource != "configmaps" || q.Action != "apply" || q.YAML != "" || q.ResourceVersion == "" {
			return mutationFailure(blocked("config", "ConfigMap 键值编辑需要匹配的对象版本。"))
		}
		raw, err := json.Marshal(q.ConfigMapData)
		if err != nil || len(raw) > maxMutationBytes {
			return mutationFailure(blocked("validation", "ConfigMap 键值超过 512 KiB 或无法编码。"))
		}
	}
	switch q.Action {
	case "scale":
		if q.Resource == "daemonsets" {
			return mutationFailure(blocked("config", "DaemonSet 不支持副本数调整。"))
		}
	case "restart", "delete", "apply":
	default:
		return mutationFailure(blocked("config", "不支持此操作。"))
	}
	live := s.currentClient(q.Profile)
	if live == nil {
		return mutationFailure(streamOffline())
	}
	query := readQuery{Profile: q.Profile, Resource: q.Resource, Namespace: q.Namespace, Name: q.Name, UID: q.UID}
	path, _, bad := query.target(live.client, true)
	if bad != nil {
		return mutationFailure(bad)
	}
	ctx, cancel := context.WithTimeout(parent, 12*time.Second)
	defer cancel()
	stop := context.AfterFunc(live.lifetime, cancel)
	defer stop()
	target := workloadTarget{q, live, path}
	switch command {
	case "commitMutation", "checkMutation":
		check := command == "checkMutation"
		plan, bad := s.takePreview(live, q, check)
		if bad != nil {
			if check {
				return mutationResult{State: "unverified", Stage: bad.stage, Error: bad.message, Hint: "请手动检查原集群。不要重复提交。"}
			}
			return mutationFailure(bad)
		}
		if check {
			result := target.verify(ctx, plan)
			if s.currentClient(q.Profile) != live {
				return mutationResult{State: "unverified", Stage: "session", Hint: "核对期间连接已改变，请人工检查原集群。"}
			}
			return result
		}
		// The preflight is mandatory. It does not replace UID + RV checks on
		// the mutation request, which close the race after this final GET.
		obj, bad := target.current(ctx)
		if bad != nil {
			return mutationReadFailure(bad)
		}
		if !time.Now().Before(plan.expires) || obj.version() != plan.version {
			return mutationFailure(staleMutation())
		}
		if bad = target.allowed(obj); bad != nil {
			return mutationFailure(bad)
		}
		if ctx.Err() != nil || s.currentClient(q.Profile) != live {
			return mutationFailure(streamOffline())
		}
		if q.mergeEdit() && target.fingerprint(obj) != plan.source {
			return mutationFailure(staleMutation())
		}
		wire, bad := target.wirePatch(obj, plan.body)
		if bad != nil {
			return mutationFailure(bad)
		}
		result, bad := target.send(ctx, wire, false)
		if bad != nil && bad.stage != "ambiguous" {
			return mutationFailure(bad)
		}
		if bad != nil || !target.accepted(result, plan.expected) {
			// A client timeout or an invalid success body is not evidence
			// that the API rejected the write. Never automatically replay.
			msg := "提交结果未知，请只读核对当前对象，避免重复操作。"
			outcome := mutationResult{State: "ambiguous", Stage: "ambiguous", Error: msg, Hint: plan.hint, ResourceVersion: plan.version}
			if ctx.Err() == nil && s.currentClient(q.Profile) == live {
				check := target.verify(ctx, plan)
				outcome.Error += " " + check.Hint
				if check.Stage == "auth" || check.ReadDenied {
					outcome.Stage, outcome.ReadDenied = check.Stage, check.ReadDenied
				}
			}
			return outcome
		}
		return mutationResult{State: "committed", ResourceVersion: result.version(), Hint: plan.hint}
	case "editDocument", "previewMutation":
		obj, bad := target.current(ctx)
		if bad != nil {
			return mutationReadFailure(bad)
		}
		if q.ResourceVersion != "" && obj.version() != q.ResourceVersion {
			return mutationFailure(staleMutation())
		}
		if bad = target.allowed(obj); bad != nil {
			return mutationFailure(bad)
		}
		if command == "editDocument" {
			var editor string
			var hint = target.editHint()
			if q.FullDocument && q.mergeEdit() {
				editor, bad = target.fullDraft(obj)
				hint = target.fullDraftHint(obj)
			} else {
				editor, bad = target.display(obj)
			}
			if bad != nil {
				return mutationFailure(bad)
			}
			if ctx.Err() != nil || s.currentClient(q.Profile) != live {
				return mutationFailure(streamOffline())
			}
			reply := mutationResult{State: "loaded", Before: editor, ResourceVersion: obj.version(), Hint: hint}
			if q.Resource == "configmaps" && !q.FullDocument {
				reply.ConfigMap = configMapContents(obj)
			}
			return reply
		}
		before, bad := target.display(obj)
		if bad != nil {
			return mutationFailure(bad)
		}
		if q.mergeEdit() && q.ConfigMapData == nil {
			input, _ := json.Marshal(map[string]string{"yaml": q.YAML})
			if diagnostic := lintYAML(ctx, string(input)); diagnostic.Message != "" {
				return mutationFailure(blocked("validation", diagnostic.Message))
			}
		}
		body, hint, bad := target.build(obj)
		if bad != nil {
			return mutationFailure(bad)
		}
		wire, bad := target.wirePatch(obj, body)
		if bad != nil {
			return mutationFailure(bad)
		}
		result, bad := target.send(ctx, wire, true)
		if bad != nil {
			return mutationFailure(bad)
		}
		if (q.Action == "scale" || q.Action == "restart" || q.mergeEdit()) && !target.exactPatch(obj, result, wire) {
			return mutationFailure(blocked("protected", "服务端预览包含本次操作范围外的变更，已禁止提交。请检查准入策略。"))
		}
		if q.Action == "apply" {
			if !preservesMetadata(obj, result) {
				return mutationFailure(maskedWorkload())
			}
			if bad = checkApplyPolicy(obj, result); bad != nil {
				return mutationFailure(bad)
			}
			if count, ok := result.spec()["replicas"].(json.Number); ok {
				if n, err := count.Int64(); err == nil && n == 0 {
					hint = "缩容至 0 会停止全部副本。" + hint
				}
			}
		}
		after := ""
		if q.Action != "delete" {
			after, bad = target.display(result)
			if bad != nil {
				return mutationFailure(bad)
			}
			if after == before || target.fingerprint(obj) == target.fingerprint(result) {
				return mutationFailure(blocked("validation", "服务端预览没有产生变化。"))
			}
		}
		if ctx.Err() != nil || s.currentClient(q.Profile) != live {
			return mutationFailure(streamOffline())
		}
		plan := mutationPlan{active: live, binding: q.binding(), version: obj.version(), body: body, expected: target.fingerprint(result), input: q.inputDigest(), expires: time.Now().Add(previewTTL), hint: hint}
		if q.mergeEdit() {
			plan.source = target.fingerprint(obj)
		}
		token, bad := s.savePreview(plan)
		if bad != nil {
			return mutationFailure(bad)
		}
		return mutationResult{State: "preview", Token: token, Expires: plan.expires.Unix(), Before: before, After: after, Hint: hint, ResourceVersion: obj.version()}
	default:
		return mutationFailure(blocked("config", "操作无效。"))
	}
}
