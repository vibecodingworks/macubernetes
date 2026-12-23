package main

import (
	"context"
	"crypto/rand"
	"encoding/json"
	"time"

	"github.com/vibecodingworks/macubernetes/engine/pb"
)

func (s *server) subscribeLogs(req *pb.Request, stream pb.Engine_SubscribeServer) error {
	var sendErr error
	send := func(reply textResult) bool {
		if sendErr != nil || stream.Context().Err() != nil {
			return false
		}
		var msg *pb.Response
		msg, sendErr = payload(reply, nil)
		if sendErr == nil {
			sendErr = stream.Send(msg)
		}
		return sendErr == nil
	}
	var q readQuery
	if json.Unmarshal([]byte(req.Payload), &q) != nil {
		send(textResult{Stage: "config", Error: "日志请求无效。"})
		return sendErr
	}
	if bad := s.followLogs(stream.Context(), q, send); bad != nil {
		// Network failure may reach this stream before the Pod watch goes offline.
		// A clean EOF or a revoked permission must still stop following.
		send(textResult{Stage: bad.stage, Error: bad.message, ReadDenied: bad.readDenied, ResumeOnReconnect: !bad.fatal})
	}
	return sendErr
}

func (s *server) followLogs(parent context.Context, q readQuery, send func(textResult) bool) (bad *problem) {
	if bad = q.validateLog(true); bad != nil {
		return bad
	}
	live := s.currentClient(q.Profile)
	if live == nil {
		return streamOffline()
	}
	k := live.client
	path, ns, bad := q.target(k, true)
	if bad != nil {
		return bad
	}
	q.Namespace = ns
	ctx, cancel := context.WithCancelCause(parent)
	defer cancel(nil)
	// Reuse the Pod watch invalidation path. The internal ID cannot be
	// addressed by terminal controls; cancel this RPC to stop following.
	id := "/log/" + rand.Text()
	stream := &podStream{ctx: ctx, cancel: cancel, live: live, query: q}
	if bad = s.register(id, stream); bad != nil {
		return bad
	}
	send = boundedPodSend(stream, send)
	defer func() {
		s.mu.Lock()
		delete(s.streams, id)
		s.mu.Unlock()
		if parent.Err() != nil {
			bad = nil
			return
		}
		if reason, ok := context.Cause(ctx).(*problem); ok {
			bad = reason
			return
		}
		if s.currentClient(q.Profile) != live {
			bad = streamOffline()
		}
	}()
	stop := context.AfterFunc(live.lifetime, func() { cancel(streamOffline()) })
	defer stop()
	setup := time.AfterFunc(12*time.Second, func() { cancel(blocked("api", "建立日志流超时，请检查连接。")) })
	defer setup.Stop()
	data, bad := q.fetchObject(ctx, k, path)
	if bad != nil {
		return bad
	}
	endpoint, bad := q.logEndpoint(path, data, true)
	if bad != nil {
		return bad
	}
	body, bad := k.getAs(ctx, endpoint, logAccept, readStatus("pods/log"))
	if bad != nil {
		return bad
	}
	stopClose := context.AfterFunc(ctx, func() { body.Close() })
	defer func() {
		if stopClose() {
			body.Close()
		}
	}()
	window := newLogWindow(q.logLines())
	done := make(chan error, 1)
	go func() { done <- window.read(ctx, body) }()

	// A log URL is name-based. Recheck after opening it, before publishing
	// any bytes, and periodically while idle as well as on the final frame.
	check := func() *problem {
		probe, stop := context.WithTimeout(ctx, 4*time.Second)
		defer stop()
		_, bad := q.fetchObject(probe, k, path)
		return bad
	}
	refresh := time.NewTicker(4 * time.Second)
	defer refresh.Stop()
	first, sentText := true, false
	var next time.Time
	var end *problem
	dirty := window.dirty
	delay := time.After(25 * time.Millisecond)
	for {
		select {
		case <-ctx.Done():
			return nil
		case <-refresh.C:
			if bad = check(); bad != nil {
				return bad
			}
		case <-dirty:
			dirty = nil
			if delay == nil {
				delay = time.After(max(0, time.Until(next)))
			}
		case err := <-done:
			done = nil
			if err != nil {
				return networkIssue(err)
			}
			end = blocked("api", "日志流已结束。请检查容器状态，如需继续请重新开启跟随。")
			if delay == nil {
				select {
				case <-dirty:
					dirty = nil
					delay = time.After(max(0, time.Until(next)))
				default:
					return end
				}
			}
		case <-delay:
			// Capture first, then verify the identity for exactly that frame.
			// Headers can precede the first complete line by many minutes.
			frame := window.snapshot()
			if first || (!sentText && frame.Text != "") || end != nil {
				if bad = check(); bad != nil {
					return bad
				}
				if first {
					setup.Stop()
					first = false
				}
			}
			if ctx.Err() != nil || s.currentClient(q.Profile) != live {
				return streamOffline()
			}
			if !send(frame) {
				return nil
			}
			sentText = sentText || frame.Text != ""
			if end != nil {
				return end
			}
			next = time.Now().Add(250 * time.Millisecond)
			delay = nil
			dirty = window.dirty
		}
	}
}
