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

	lines := []string{
		"INFO  loading configuration",
		"INFO  connecting to cache",
		"DEBUG token=synthetic-log-canary",
		"INFO  started HTTP listener",
		"INFO  GET /readyz 200 1ms",
		"INFO  GET /api/v1/orders 200 18ms",
		"WARN  upstream response time 218ms",
		"INFO  GET /api/v1/orders/42 200 11ms",
		"INFO  POST /api/v1/orders 201 24ms",
		"INFO  GET /readyz 200 1ms",
	}
	end := l.start
	session := "current"
	if previous {
		session = "previous"
		end = end.Add(-5 * time.Minute)
		lines[8] = "WARN  received termination signal"
		lines[9] = "INFO  shutdown complete"
	}
	if mode == "large-log" {
		lines[len(lines)-1] = "INFO  " + strings.Repeat("x", (1<<20)+256)
	}
	tail := len(lines)
	if q.Has("tailLines") {
		n, err := strconv.Atoi(q.Get("tailLines"))
		if err != nil || n < 0 {
			status(http.StatusBadRequest, "BadRequest")
			return
		}
		tail = min(tail, n)
	}
	var text strings.Builder
	for i := len(lines) - tail; i < len(lines); i++ {
		if q.Get("timestamps") == "true" {
			text.WriteString(end.Add(time.Duration(i+1-len(lines))*time.Second).Format(time.RFC3339) + " ")
		}
		fmt.Fprintf(&text, "%s/%s %s %s\n", meta["name"], container, session, lines[i])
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
	if _, err := fmt.Fprint(w, data); err != nil || q.Get("follow") != "true" {
		return
	}
	w.(http.Flusher).Flush()
	tick := time.NewTicker(2 * time.Second)
	defer tick.Stop()
	for {
		select {
		case <-r.Context().Done():
			return
		case t := <-tick.C:
			if l.modeFor(id) == "blackhole" {
				continue
			}
			if _, err := fmt.Fprintf(w, "%s INFO GET /healthz 200 OK\n", t.UTC().Format(time.RFC3339)); err != nil {
				return
			}
			w.(http.Flusher).Flush()
		}
	}
}
