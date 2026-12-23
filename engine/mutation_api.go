package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"maps"
	"net/http"
	"net/url"
	"reflect"
	"strconv"
	"time"
)

func readWorkload(body io.ReadCloser, status *mutationStatus) (workload, *problem) {
	defer body.Close()
	raw, err := io.ReadAll(io.LimitReader(body, maxObjectBytes+1))
	if err != nil {
		return nil, networkIssue(err)
	}
	if len(raw) > maxObjectBytes {
		return nil, blocked("api", "对象过大，无法验证工作负载。")
	}
	obj := decodeWorkload(raw)
	if obj == nil || (status != nil && obj["kind"] == "Status" && json.Unmarshal(raw, status) != nil) {
		return nil, blocked("api", "无法验证工作负载响应。")
	}
	return obj, nil
}

func (w workloadTarget) get(ctx context.Context) (workload, *problem) {
	body, bad := w.live.client.getMutationObject(ctx, w.path, w.apiGroup(), w.Resource, w.Name, w.UID, readStatus(w.Resource))
	if bad != nil {
		return nil, bad
	}
	obj, bad := readWorkload(body, nil)
	if bad != nil {
		return nil, bad
	}
	if !w.matches(obj) {
		return nil, staleMutation()
	}
	return obj, nil
}

func (w workloadTarget) current(ctx context.Context) (workload, *problem) {
	obj, bad := w.get(ctx)
	if bad != nil && bad.stage == "missing" {
		return nil, staleMutation()
	}
	return obj, bad
}

func (w workloadTarget) writeRejection(code int) *problem {
	switch code {
	case http.StatusForbidden:
		verb := "patch"
		if w.Action == "delete" {
			verb = "delete"
		}
		resource := w.Resource
		if group := w.apiGroup(); group != "" {
			resource += "." + group
		}
		return blocked("rbac", fmt.Sprintf("当前身份无权执行此变更（403，%s %s）。", verb, resource))
	case http.StatusConflict:
		if w.Action == "apply" && !w.mergeEdit() {
			return blocked("stale", "Apply 冲突（409），可能是对象版本已变化或字段归其他管理器所有。请重新读取并核对，未强制覆盖。")
		}
		return staleMutation()
	case http.StatusNotFound, http.StatusGone:
		return staleMutation()
	case http.StatusBadRequest, http.StatusUnprocessableEntity, http.StatusUnsupportedMediaType:
		if w.mergeEdit() {
			return blocked("validation", "服务端拒绝补丁，请刷新版本并检查字段类型、不可变字段及准入策略。")
		}
		return blocked("validation", "服务端拒绝清单、前置条件或变更策略，请刷新后检查。")
	default:
		return statusIssue(code)
	}
}

func (w workloadTarget) send(ctx context.Context, body []byte, dry bool) (workload, *problem) {
	params := url.Values{}
	method, mime := http.MethodPatch, "application/merge-patch+json"
	if w.Action == "delete" {
		method, mime = http.MethodDelete, "application/json"
		if dry {
			// Include the dry-run flag in DeleteOptions as well as the query.
			var opts map[string]any
			if json.Unmarshal(body, &opts) != nil {
				return nil, blocked("config", "删除预览无效。")
			}
			opts["dryRun"] = []string{"All"}
			body, _ = json.Marshal(opts)
		}
	} else {
		params.Set("fieldValidation", "Strict")
		if w.Action == "apply" && !w.mergeEdit() {
			mime = "application/apply-patch+yaml"
			params.Set("fieldManager", "macubernetes")
		}
	}
	if dry {
		params.Set("dryRun", "All")
	}
	endpoint := w.path
	if len(params) > 0 {
		endpoint += "?" + params.Encode()
	}
	// The body is intentionally non-rewindable (GetBody == nil). Use the
	// authenticated transport directly so no HTTP redirect can replay it.
	req, err := http.NewRequestWithContext(ctx, method, endpoint, io.NopCloser(bytes.NewReader(body)))
	if err != nil {
		return nil, blocked("config", "工作负载请求无效。")
	}
	req.ContentLength = int64(len(body))
	req.Header.Set("Content-Type", mime)
	req.Header.Set("Accept", "application/json")
	if w.live.lifetime.Err() != nil || ctx.Err() != nil {
		return nil, streamOffline()
	}
	uncertain := blocked("ambiguous", "无法确认服务端是否已执行变更。")
	resp, err := w.live.client.http.Transport.RoundTrip(req)
	if err != nil {
		if dry {
			return nil, networkIssue(err)
		}
		return nil, uncertain
	}
	if resp.StatusCode != http.StatusOK && resp.StatusCode != http.StatusAccepted {
		resp.Body.Close()
		if !dry && (resp.StatusCode < 300 || resp.StatusCode >= 500 || resp.StatusCode == 408) {
			return nil, uncertain
		}
		return nil, w.writeRejection(resp.StatusCode)
	}
	var status mutationStatus
	obj, bad := readWorkload(resp.Body, &status)
	if bad == nil && w.matches(obj) {
		return obj, nil
	}
	if bad == nil && w.Action == "delete" && status.confirmsDelete(w.apiGroup(), w.Resource, readRoutes[w.Resource].kind, w.Name, w.UID) {
		return obj, nil
	}
	if !dry {
		return nil, uncertain
	}
	if bad != nil {
		return nil, bad
	}
	return nil, staleMutation()
}

func (w workloadTarget) verify(parent context.Context, p mutationPlan) mutationResult {
	ctx, cancel := context.WithTimeout(parent, 4*time.Second)
	defer cancel()
	obj, bad := w.get(ctx)
	if w.live.lifetime.Err() != nil {
		return mutationFailure(streamOffline())
	}
	result := mutationResult{State: "unverified", Hint: "当前对象与预览不一致。请刷新并检查工作负载及事件。"}
	if bad != nil {
		if bad.stage == "missing" && w.Action == "delete" {
			result.State = "verified"
			result.Hint = "当前路径已无该对象。只读检查无法证明由哪次请求删除。"
		} else {
			result.Stage, result.Error = bad.stage, bad.message
			result.ReadDenied = bad.stage == "rbac"
			result.Hint = "未能核对原对象，请稍后再次只读检查。"
		}
		return result
	}
	result.ResourceVersion = obj.version()
	if w.Action == "delete" {
		if obj.meta()["deletionTimestamp"] != nil {
			result.State = "verified"
			result.Hint = "原对象已进入删除流程，后台清理仍可能进行中。"
		}
		return result
	}
	if w.accepted(obj, p.expected) {
		result.State = "verified"
		result.Hint = "只读检查显示当前配置符合预览。请继续核对滚动更新及就绪状态。"
	}
	return result
}

// Server-side Apply can remove a field omitted by its previous field owner.
// Reject a preview that alters protected top-level metadata outside the diff.
func preservesMetadata(before, after workload) bool {
	for _, key := range []string{"finalizers", "ownerReferences"} {
		if !reflect.DeepEqual(before.meta()[key], after.meta()[key]) {
			return false
		}
	}
	old, current := before.meta()["annotations"], after.meta()["annotations"]
	if reflect.DeepEqual(old, current) {
		return true
	}
	if before["kind"] != "DaemonSet" || after["kind"] != "DaemonSet" {
		return false
	}
	// Older API servers increment this generated counter during DaemonSet
	// template changes. No other annotation may be changed by omission.
	const generation = "deprecated.daemonset.template.generation"
	a, b := fields(old), fields(current)
	stamp, _ := a[generation].(string)
	n, err := strconv.ParseUint(stamp, 10, 63)
	if err != nil || n == 0 || stamp != strconv.FormatUint(n, 10) || b[generation] != strconv.FormatUint(n+1, 10) {
		return false
	}
	expected := maps.Clone(a)
	expected[generation] = b[generation]
	return reflect.DeepEqual(expected, b)
}
