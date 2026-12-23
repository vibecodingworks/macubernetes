package main

import (
	"fmt"
	"time"
)

// Kubernetes prepends an RFC3339 timestamp to each physical stdout line
// when requested. SGR belongs to the application and never spans records.
func sgr(code, text string) string   { return "\x1b[" + code + "m" + text + "\x1b[0m" }
func info(message string) string     { return sgr("32", "INFO") + "  " + message }
func debug(message string) string    { return sgr("38;5;68", "DEBUG") + " " + message }
func warn(message string) string     { return sgr("33", "WARN") + "  " + message }
func logError(message string) string { return sgr("1;31", "ERROR") + " " + message }
func accent(message string) string   { return sgr("38;2;60;162;151", message) }

func history(container, pod string, previous bool) []string {
	lines := []string{
		info("Starting " + container + "  listen=:8080"),
		debug("Loading routes from /etc/service/routes.yaml"),
		info("Loaded 18 routes and 4 upstreams"),
		// A fixed, non-credential marker exercises the engine's scrubber.
		"DEBUG token=synthetic-log-canary",
	}
	switch container {
	case "api-gateway":
		lines = append(lines,
			debug("Service discovery  namespace=default  refresh=30s"),
			info("Connected to cache  pool=12  latency=3ms"),
			info("HTTP server ready on :8080"),
			info("GET /v1/catalog  200  14ms  req=88e31c"),
			debug("Cache hit  key=catalog:featured"),
			info("GET /v1/cart  200  6ms"),
			info("POST /v1/orders  "+accent("201")+"  32ms  req=835c92"),
			`{"level":"info","event":"order.accepted","id":4821,"items":3}`,
			debug("Published order.created  partition=2  offset=10572"),
			info("GET /v1/orders/4821  200  9ms"),
			warn("Slow upstream  service=billing-api  elapsed=418ms"),
			info("GET /v1/invoices  200  423ms"),
			debug("Refreshing endpoints for inventory.default.svc"),
			logError("GET /v1/stock  504  1.5s  req=c31f2a"),
			"      upstream timeout: context deadline exceeded",
			"      at gateway.inventory.fetch (inventory.go:87)",
			warn("Opened circuit for inventory  cooldown=5s"),
			info("Serving cached stock  age=12s"),
			info("GET /v1/stock  200  8ms"),
			debug("Health probe succeeded  upstream=inventory"),
			info("Inventory circuit closed  healthy=3/3"),
			info("PATCH /v1/cart  204  18ms"),
			`{"level":"info","event":"cache.refresh","entries":64,"ms":12}`,
			info("GET /v1/catalog?page=2  200  11ms"),
			debug("Connection pool  active=3  idle=9"),
			info("GET /metrics  200  2ms"),
		)
	case "proxy":
		lines = append(lines,
			info("Proxy listener ready  protocol=h2"),
			debug("Endpoint discovery  cluster=local-gateway"),
			info("GET /v1/products  200  upstream=127.0.0.1:8080"),
			warn("Upstream connection reset  attempt=1"),
			info("Retry succeeded  elapsed=24ms"),
			debug("Connection reuse  active=3  idle=5"),
			info("POST /v1/orders  201  tx=419B"),
			info("Drain check  pending=0"),
		)
	default:
		lines = append(lines,
			info("Worker pool online  workers=4"),
			debug("Polling queue  backlog=12"),
			info("Batch complete  records=12  elapsed=27ms"),
			warn("Slow downstream  elapsed=253ms"),
			info("Recovered connection  attempts=1"),
			debug("Checkpoint saved  offset=15021"),
			info("GET /metrics  200  3ms"),
		)
	}
	// Only the final two rows identify the sample container and generation.
	// That keeps the main service output uncluttered and tail selection clear.
	if previous {
		end := sgr("2", pod+"/"+container+" previous")
		return append(lines, warn("Received SIGTERM  ")+end, info("shutdown complete  ")+end)
	}
	end := sgr("2", pod+"/"+container+" current")
	return append(lines, debug("Readiness passed  ")+end, info("GET /readyz 200 1ms  ")+end)
}

const logInterval = 1300 * time.Millisecond

func liveLog(container string, n int) string {
	if n == 0 {
		return info("GET /healthz 200 OK  1ms")
	}
	if container == "proxy" {
		if n%3 == 0 {
			return debug(fmt.Sprintf("Reused upstream connection  active=%d", 1+n%8))
		}
		return info(fmt.Sprintf("GET /v1/catalog  200  upstream=127.0.0.1:8080  %dms", 5+n%27))
	}
	if container != "api-gateway" {
		return info(fmt.Sprintf("%s  processed batch=%d  records=%d  elapsed=%dms", container, n, 4+n%17, 8+n%31))
	}
	switch n % 12 {
	case 1:
		return info(fmt.Sprintf("GET /v1/products/%d  200  %dms", 924+n, 5+n%16))
	case 2:
		return debug(fmt.Sprintf("Cache hit  key=product:%d", 923+n))
	case 3:
		return info(fmt.Sprintf("POST /v1/orders  %s  %dms  req=%06x", accent("201"), 23+n%19, 0xa35bd0+n))
	case 4:
		return debug(fmt.Sprintf("Published order.created  partition=%d  offset=%d", n%5, 10572+n))
	case 5:
		return info(fmt.Sprintf("GET /v1/cart  200  %dms", 3+n%11))
	case 6:
		return warn(fmt.Sprintf("Slow upstream  service=shipping  elapsed=%dms", 271+n%110))
	case 7:
		return info(fmt.Sprintf("GET /v1/shipping  200  %dms", 278+n%110))
	case 8:
		return info(fmt.Sprintf("PUT /v1/cart  204  %dms", 9+n%17))
	case 9:
		return debug(fmt.Sprintf("Worker queue drained  total=%d", 8900+n))
	case 10:
		return info(fmt.Sprintf("GET /metrics  200  %dms", 1+n%4))
	case 11:
		return info(fmt.Sprintf("GET /v1/orders/%d  200  %dms", 4821+n, 7+n%13))
	default:
		return info("GET /healthz 200 OK  1ms")
	}
}
