package main

import (
	"fmt"
	"net/http"
	"strconv"
	"strings"
	"time"
)

// Only serve generated text. Previous logs require a container that has
// restarted, and the optional replacement mode changes identity mid-read.
func (l *lab) podLog(id string, pod obj, w http.ResponseWriter, r *http.Request, status func(int, string)) {
	// Match apiserver content negotiation before handing off the text stream.
	if r.Header.Get("Accept") == "text/plain" {
		status(http.StatusNotAcceptable, "NotAcceptable")
		return
	}
	mode := l.modeFor(id)
	if mode == "logs-forbidden" {
		status(http.StatusForbidden, "Forbidden")
		return
	}
	meta := pod["metadata"].(obj)
	states := pod["status"].(obj)["containerStatuses"].([]obj)
	q := r.URL.Query()
	container := q.Get("container")
	if container == "" {
		container = states[0]["name"].(string)
	}
	count := -1
	for _, entry := range states {
		if entry["name"] == container {
			count = entry["restartCount"].(int)
		}
	}
	previous := q.Get("previous") == "true"
	if count < 0 || (previous && count == 0) {
		status(http.StatusBadRequest, "BadRequest")
		return
	}

	follow := q.Get("follow") == "true"
	if follow && mode == "logs-transient" {
		status(http.StatusServiceUnavailable, "ServiceUnavailable")
		return
	}
	if previous && follow {
		status(http.StatusBadRequest, "BadRequest")
		return
	}
	lines := history(container, meta["name"].(string), previous)
	end := time.Now().UTC()
	if previous {
		end = l.start.Add(-5 * time.Minute)
	}
	if mode == "large-log" {
		lines[len(lines)-1] = "INFO  " + strings.Repeat("x", (1<<20)+256)
		if follow {
			// A valid line large enough to fill an unread gRPC window.
			// The oversized line above is discarded by the streaming parser.
			lines[len(lines)-2] = "INFO  " + strings.Repeat("x", 256<<10)
		}
	}
	tail := len(lines)
	// The protocol smoke client asks for follow without a tail count.
	// Its historical window has always been ten lines.
	if follow && !q.Has("tailLines") {
		tail = min(tail, 10)
	}
	if q.Has("tailLines") {
		n, err := strconv.Atoi(q.Get("tailLines"))
		if err != nil || n < 0 {
			status(http.StatusBadRequest, "BadRequest")
			return
		}
		tail = min(tail, n)
	}
	record := func(stamp time.Time, line string) string {
		if q.Get("timestamps") == "true" {
			line = stamp.UTC().Format(time.RFC3339Nano) + " " + line
		}
		return line + "\n"
	}
	var text strings.Builder
	for i := len(lines) - tail; i < len(lines); i++ {
		text.WriteString(record(end.Add(time.Duration(i+1-len(lines))*time.Second), lines[i]))
	}
	data := text.String()
	if q.Has("limitBytes") {
		limit, err := strconv.Atoi(q.Get("limitBytes"))
		if err != nil || limit <= 0 {
			status(http.StatusBadRequest, "BadRequest")
			return
		}
		if len(data) > limit {
			data = data[len(data)-limit:]
		}
	}
	if mode == "replaced-during-log" {
		l.replaced.Store(meta["uid"].(string))
	}
	w.Header().Set("Content-Type", "text/plain; charset=utf-8")
	if _, err := fmt.Fprint(w, data); err != nil || !follow {
		return
	}
	l.logFollowers.Add(1)
	defer l.logFollowers.Add(-1)
	flusher := w.(http.Flusher)
	flusher.Flush()
	tick := time.NewTicker(logInterval)
	defer tick.Stop()
	for n := 0; ; {
		select {
		case <-r.Context().Done():
			return
		case stamp := <-tick.C:
			switch l.modeFor(id) {
			case "blackhole":
				continue
			case "logs-eof", "api-down":
				return
			case "logs-transient":
				// Fail only this response. The Pod watch remains healthy.
				panic(http.ErrAbortHandler)
			}
			if _, err := fmt.Fprint(w, record(stamp, liveLog(container, n))); err != nil {
				return
			}
			n++
			flusher.Flush()
		}
	}
}
