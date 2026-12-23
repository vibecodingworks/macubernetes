package main

import (
	"context"
	"crypto/hmac"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"sync"
)

func opaqueFailure(code int, verb string) *problem {
	switch code {
	case http.StatusForbidden:
		return blocked("rbac", fmt.Sprintf("当前身份无权执行 Secret 操作（403，%s secrets）。", verb))
	case http.StatusNotFound, http.StatusConflict, http.StatusGone:
		return secretStale()
	case http.StatusBadRequest, http.StatusUnprocessableEntity, http.StatusRequestEntityTooLarge:
		return blocked("validation", "服务端拒绝了此 Secret 变更，请检查名称、键名、大小和策略。")
	default:
		return statusIssue(code)
	}
}

func (t secretTarget) get(ctx context.Context) (opaqueObject, *problem) {
	body, bad := t.live.client.getAs(ctx, t.path+"/"+t.Name, "application/json", func(code int) *problem {
		if code == http.StatusNotFound {
			return blocked("missing", "指定的 Secret 不存在。")
		}
		return opaqueFailure(code, "get")
	})
	var o opaqueObject
	if bad != nil {
		return o, bad
	}
	if !decodeExtra(body, 4<<20, &o) {
		return o, blocked("api", "无法验证 Secret 响应或内容超出限制。")
	}
	return o, t.validateObject(o, false)
}

// net/http may close the request body asynchronously. Erase our own byte
// buffer as the transport consumes it, including any unread tail on Close.
type opaqueBody struct {
	mu        sync.Mutex
	remaining []byte
}

func (b *opaqueBody) Read(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if len(b.remaining) == 0 {
		return 0, io.EOF
	}
	n := copy(p, b.remaining)
	clear(b.remaining[:n])
	b.remaining = b.remaining[n:]
	return n, nil
}

func (b *opaqueBody) Close() error {
	b.mu.Lock()
	defer b.mu.Unlock()
	clear(b.remaining)
	b.remaining = nil
	return nil
}

// No redirects and no GetBody. This is a single, non-replayable request
// through the already-authenticated cluster transport, including SSH.
func (t secretTarget) send(ctx context.Context, patch map[string][]byte, dry bool) (opaqueObject, *problem) {
	var obj opaqueObject
	method, verb, mime := http.MethodPatch, "patch", "application/merge-patch+json"
	path := t.path + "/" + t.Name
	pre := map[string]string{"uid": t.UID, "resourceVersion": t.ResourceVersion}
	body := map[string]any{"metadata": pre, "data": patch}
	switch t.Action {
	case "create":
		method, verb, mime, path = http.MethodPost, "create", "application/json", t.path
		body = map[string]any{"apiVersion": "v1", "kind": "Secret", "type": "Opaque", "metadata": map[string]string{"name": t.Name, "namespace": t.Namespace}, "data": patch}
	case "delete":
		method, verb, mime = http.MethodDelete, "delete", "application/json"
		body = map[string]any{"apiVersion": "v1", "kind": "DeleteOptions", "preconditions": pre, "propagationPolicy": "Background"}
		if dry {
			body["dryRun"] = []string{"All"}
		}
	}
	if dry {
		path += "?dryRun=All"
	}
	raw, err := json.Marshal(body)
	if err != nil {
		return obj, blocked("validation", "无法编码 Secret 请求。")
	}
	encoded := &opaqueBody{remaining: raw}
	req, err := http.NewRequestWithContext(ctx, method, path, encoded)
	if err != nil {
		encoded.Close()
		return obj, blocked("config", "Secret API 地址无效。")
	}
	req.ContentLength = int64(len(raw))
	req.Header.Set("Accept", "application/json")
	req.Header.Set("Content-Type", mime)
	if ctx.Err() != nil || t.live.lifetime.Err() != nil {
		encoded.Close()
		return obj, streamOffline()
	}
	uncertain := blocked("ambiguous", "无法确认 Secret 是否已改变。")
	resp, err := t.live.client.http.Transport.RoundTrip(req)
	if err != nil {
		if dry {
			return obj, networkIssue(err)
		}
		return obj, uncertain
	}
	if resp.StatusCode != http.StatusOK && resp.StatusCode != http.StatusCreated && resp.StatusCode != http.StatusAccepted {
		resp.Body.Close()
		if !dry && (resp.StatusCode < 300 || resp.StatusCode >= 500 || resp.StatusCode == 408) {
			return obj, uncertain
		}
		return obj, opaqueFailure(resp.StatusCode, verb)
	}
	if !decodeExtra(resp.Body, 4<<20, &obj) {
		if dry {
			return obj, blocked("api", "无法核对服务端预览。")
		}
		return obj, uncertain
	}
	if t.Action == "delete" && obj.Kind == "Status" && obj.Status == "Success" &&
		(obj.Details.Name == "" || obj.Details.Name == t.Name) && (obj.Details.UID == "" || obj.Details.UID == t.UID) {
		return obj, nil
	}
	if bad := t.validateObject(obj, dry && t.Action == "create"); bad != nil {
		if !dry {
			return obj, uncertain
		}
		return obj, bad
	}
	return obj, nil
}

func (s *server) verifySecret(ctx context.Context, t secretTarget, plan secretReceipt) secretResult {
	obj, bad := t.get(ctx)
	defer obj.wipe()
	result := secretResponse("unverified")
	result.Hint = "未能核对该 Secret 的最终状态。请手动检查原集群，避免重复提交。"
	if bad != nil {
		if t.Action == "delete" && bad.stage == "missing" {
			result.State = "verified"
			result.Hint = "原连接中已找不到该 Secret。无法确定是哪次操作删除了它。"
		} else {
			result.Error, result.Stage = bad.message, bad.stage
		}
		return result
	}
	result.ResourceVersion = obj.Metadata.ResourceVersion
	if t.Action == "delete" {
		return result
	}
	if t.Action == "create" {
		// A lost create response omits the server-assigned UID. Equality of
		// names alone cannot attribute an object to this particular request.
		result.Hint = "同名 Secret 已存在，创建响应中的 UID 无法确认。请手动检查原集群。"
		return result
	}
	digest := s.secretDigest(obj.state())
	if hmac.Equal(plan.expected[:], digest[:]) {
		result.State = "verified"
		result.Hint = "原 Secret 的当前内容与已确认的预览一致。"
	}
	return result
}
