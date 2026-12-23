package main

import (
	"context"
	"io"
	"net/http"
	"time"
)

type mutationStatus struct {
	APIVersion, Kind, Status, Reason string
	Code                             int
	Details                          struct{ Group, Kind, Name, UID string }
}

// DELETE can return the deleted object or a v1 Status. Some servers use the
// resource name in details.kind, others the Kind. Require the exact name and
// either its UID or a matching group and resource. Never accept contradictory
// details, even with HTTP 200 and status Success.
func (s mutationStatus) confirmsDelete(group, resource, kind, name, uid string) bool {
	if s.APIVersion != "v1" || s.Kind != "Status" || s.Status != "Success" || s.Reason != "" ||
		(s.Code != 0 && s.Code != http.StatusOK && s.Code != http.StatusAccepted) {
		return false
	}
	d := s.Details
	if d.Name != name || (d.Group != "" && d.Group != group) ||
		(d.Kind != "" && d.Kind != resource && d.Kind != kind) {
		return false
	}
	if d.UID != "" {
		return d.UID == uid
	}
	return d.Group == group && d.Kind != ""
}

// A gateway's bare 404 is not evidence Kubernetes no longer has the object.
// Only a v1 Status for the exact group/resource/name can confirm absence.
// In StatusDetails, kind is the plural resource (for example deployments).
func (k *kube) getMutationObject(ctx context.Context, path, group, resource, name, uid string, issue func(int) *problem) (io.ReadCloser, *problem) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, path, nil)
	if err != nil {
		return nil, blocked("config", "资源 API 地址无效。")
	}
	req.Header.Set("Accept", "application/json")
	resp, err := k.http.Do(req)
	if err != nil {
		return nil, networkIssue(err)
	}
	switch resp.StatusCode {
	case http.StatusOK:
		return resp.Body, nil
	case http.StatusNotFound:
		var status mutationStatus
		if decodeExtra(resp.Body, 64<<10, &status) && status.APIVersion == "v1" && status.Kind == "Status" &&
			status.Status == "Failure" && status.Code == http.StatusNotFound && status.Reason == "NotFound" &&
			status.Details.Group == group && status.Details.Kind == resource && status.Details.Name == name &&
			(status.Details.UID == "" || status.Details.UID == uid) {
			return nil, blocked("missing", "指定对象不存在。")
		}
		return nil, blocked("api", "收到未能确认目标身份的 404，无法判断对象是否存在。请检查 API 路径和网关。")
	default:
		resp.Body.Close()
		return nil, issue(resp.StatusCode)
	}
}

// A named Secret create has no UID precondition for its parent namespace.
// Bind the active namespace before dry-run and recheck immediately before
// submission. A postflight detects a switch during the last GET/POST gap,
// but cannot prevent it atomically. Never retry or delete as compensation.
func (s *server) activeNamespace(parent context.Context, t secretTarget) ([32]byte, *problem) {
	var zero [32]byte
	ctx, cancel := context.WithTimeout(parent, 4*time.Second)
	defer cancel()
	k := t.live.client
	body, bad := k.getAs(ctx, k.base+"/api/v1/namespaces/"+t.Namespace, "application/json", func(code int) *problem {
		switch code {
		case http.StatusForbidden:
			return blocked("rbac", "新建 Secret 需要读取目标命名空间（403，get namespaces）。请申请该权限。")
		case http.StatusNotFound, http.StatusGone:
			return blocked("stale", "目标命名空间不存在或不可访问，请刷新并检查 get namespaces 权限。")
		default:
			return statusIssue(code)
		}
	})
	if bad != nil {
		if bad.stage == "api" {
			return zero, blocked("api", "无法核对目标命名空间（get namespaces），请检查连接和 API 服务。")
		}
		return zero, bad
	}
	var ns struct {
		APIVersion, Kind string
		Metadata         struct {
			Name, UID         string
			DeletionTimestamp *string
		}
		Status struct{ Phase string }
	}
	if !decodeExtra(body, 1<<20, &ns) || ns.APIVersion != "v1" || ns.Kind != "Namespace" ||
		ns.Metadata.Name != t.Namespace || !extraUID.MatchString(ns.Metadata.UID) {
		return zero, blocked("api", "命名空间响应缺少可信的名称或 UID，无法核对目标（get namespaces）。")
	}
	if ns.Status.Phase != "Active" || ns.Metadata.DeletionTimestamp != nil {
		return zero, blocked("stale", "目标命名空间未处于 Active 状态或正在删除，不能新建 Secret。")
	}
	return s.secretDigest(ns.Metadata.UID), nil
}

func namespaceChanged() *problem {
	return blocked("stale", "同名命名空间已被替换，请重新选择目标并预览。")
}
