package server

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"log/slog"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/johirulalam/devops-task/internal/config"
)

var testInfo = BuildInfo{Version: "1.2.3", Commit: "abc1234", GoVersion: "go-test", Environment: "test"}

func newTestServer(t *testing.T, mutate ...func(*config.Config)) (*Server, *bytes.Buffer) {
	t.Helper()
	cfg, err := config.Load(func(string) string { return "" })
	if err != nil {
		t.Fatal(err)
	}
	cfg.ShutdownTimeout = 5 * time.Second
	for _, m := range mutate {
		m(&cfg)
	}
	var logs bytes.Buffer
	logger := slog.New(slog.NewJSONHandler(&logs, &slog.HandlerOptions{Level: slog.LevelDebug}))
	return New(cfg, testInfo, logger), &logs
}

func do(t *testing.T, h http.Handler, method, target string, hdr map[string]string) *httptest.ResponseRecorder {
	t.Helper()
	req := httptest.NewRequest(method, target, nil)
	for k, v := range hdr {
		req.Header.Set(k, v)
	}
	rr := httptest.NewRecorder()
	h.ServeHTTP(rr, req)
	return rr
}

func TestRoot(t *testing.T) {
	s, _ := newTestServer(t)
	rr := do(t, s.Handler(), http.MethodGet, "/", nil)

	if rr.Code != http.StatusOK {
		t.Fatalf("status = %d, want 200", rr.Code)
	}
	if ct := rr.Header().Get("Content-Type"); ct != "application/json" {
		t.Fatalf("content-type = %q", ct)
	}
	var got map[string]string
	if err := json.Unmarshal(rr.Body.Bytes(), &got); err != nil {
		t.Fatal(err)
	}
	want := map[string]string{"message": "Hello from DevOps Task!", "status": "running", "version": "1.2.3"}
	for k, v := range want {
		if got[k] != v {
			t.Errorf("%s = %q, want %q", k, got[k], v)
		}
	}
	if len(got) != len(want) {
		t.Errorf("unexpected extra fields: %v", got)
	}
}

func TestHealth(t *testing.T) {
	s, _ := newTestServer(t)
	rr := do(t, s.Handler(), http.MethodGet, "/health", nil)
	if rr.Code != http.StatusOK {
		t.Fatalf("status = %d, want 200", rr.Code)
	}
	var got healthResponse
	if err := json.Unmarshal(rr.Body.Bytes(), &got); err != nil {
		t.Fatal(err)
	}
	if got.Status != "ok" || got.Version != "1.2.3" {
		t.Fatalf("unexpected body: %+v", got)
	}
	if rr.Header().Get("Cache-Control") != "no-store" {
		t.Error("health responses must not be cached")
	}
}

func TestHealthReportsDraining(t *testing.T) {
	s, _ := newTestServer(t)
	s.draining.Store(true)
	rr := do(t, s.Handler(), http.MethodGet, "/health", nil)
	if rr.Code != http.StatusServiceUnavailable || !strings.Contains(rr.Body.String(), `"draining"`) {
		t.Fatalf("got %d %s, want 503 draining", rr.Code, rr.Body.String())
	}
}

func TestUnknownRouteAndMethod(t *testing.T) {
	s, _ := newTestServer(t)
	if rr := do(t, s.Handler(), http.MethodGet, "/does-not-exist", nil); rr.Code != http.StatusNotFound {
		t.Errorf("unknown path: status = %d, want 404", rr.Code)
	}
	if rr := do(t, s.Handler(), http.MethodPost, "/", nil); rr.Code != http.StatusMethodNotAllowed {
		t.Errorf("POST /: status = %d, want 405", rr.Code)
	}
}

func TestMetricsExposeREDInstruments(t *testing.T) {
	s, _ := newTestServer(t, func(c *config.Config) { c.EnableFaultInjection = true })
	h := s.Handler()
	do(t, h, http.MethodGet, "/", nil)
	do(t, h, http.MethodGet, "/", nil)
	do(t, h, http.MethodGet, "/fault", nil)
	do(t, h, http.MethodGet, "/random/scanner/path", nil)

	rr := do(t, h, http.MethodGet, "/metrics", nil)
	if rr.Code != http.StatusOK {
		t.Fatalf("status = %d, want 200", rr.Code)
	}
	body := rr.Body.String()
	for _, want := range []string{
		`http_requests_total{method="GET",route="/",status="200"} 2`,
		`http_requests_total{method="GET",route="/fault",status="500"} 1`,
		`http_request_errors_total{method="GET",route="/fault"} 1`,
		`http_request_duration_seconds_bucket{method="GET",route="/",le="0.005"}`,
		`http_request_duration_seconds_count{method="GET",route="/"} 2`,
		// Unknown paths collapse into one series: no cardinality explosion.
		`http_requests_total{method="GET",route="unmatched",status="404"} 1`,
		`app_build_info{commit="abc1234",environment="test",goversion="go-test",version="1.2.3"} 1`,
		`go_goroutines`,
		`process_cpu_seconds_total`,
	} {
		if !strings.Contains(body, want) {
			t.Errorf("metrics output missing %q", want)
		}
	}
	if strings.Contains(body, "/random/scanner/path") {
		t.Error("raw request path leaked into metric labels")
	}
}

func TestMetricsAuth(t *testing.T) {
	s, _ := newTestServer(t, func(c *config.Config) { c.MetricsToken = "s3cret" })
	h := s.Handler()

	if rr := do(t, h, http.MethodGet, "/metrics", nil); rr.Code != http.StatusUnauthorized {
		t.Errorf("no token: status = %d, want 401", rr.Code)
	}
	if rr := do(t, h, http.MethodGet, "/metrics", map[string]string{"Authorization": "Bearer wrong"}); rr.Code != http.StatusUnauthorized {
		t.Errorf("wrong token: status = %d, want 401", rr.Code)
	}
	if rr := do(t, h, http.MethodGet, "/metrics", map[string]string{"Authorization": "Bearer s3cret"}); rr.Code != http.StatusOK {
		t.Errorf("valid token: status = %d, want 200", rr.Code)
	}
	// Probes must keep working without credentials.
	if rr := do(t, h, http.MethodGet, "/health", nil); rr.Code != http.StatusOK {
		t.Errorf("/health: status = %d, want 200", rr.Code)
	}
}

func TestFaultInjectionDisabledByDefault(t *testing.T) {
	s, _ := newTestServer(t)
	if rr := do(t, s.Handler(), http.MethodGet, "/fault", nil); rr.Code != http.StatusNotFound {
		t.Fatalf("status = %d, want 404 when fault injection is disabled", rr.Code)
	}
}

func TestFaultInjectionCustomStatus(t *testing.T) {
	s, _ := newTestServer(t, func(c *config.Config) { c.EnableFaultInjection = true })
	rr := do(t, s.Handler(), http.MethodGet, "/fault?status=503&delay=1ms", nil)
	if rr.Code != http.StatusServiceUnavailable {
		t.Fatalf("status = %d, want 503", rr.Code)
	}
	// Out-of-range codes fall back to 500 rather than returning e.g. 200.
	rr = do(t, s.Handler(), http.MethodGet, "/fault?status=200", nil)
	if rr.Code != http.StatusInternalServerError {
		t.Fatalf("status = %d, want 500", rr.Code)
	}
}

func TestRequestIDPropagation(t *testing.T) {
	s, _ := newTestServer(t)
	rr := do(t, s.Handler(), http.MethodGet, "/", map[string]string{requestIDHeader: "abc-123"})
	if got := rr.Header().Get(requestIDHeader); got != "abc-123" {
		t.Errorf("request id = %q, want client-supplied value", got)
	}
	rr = do(t, s.Handler(), http.MethodGet, "/", map[string]string{requestIDHeader: "bad id\nwith newline"})
	if got := rr.Header().Get(requestIDHeader); got == "" || strings.ContainsAny(got, " \n") {
		t.Errorf("unsafe request id must be replaced, got %q", got)
	}
}

func TestStructuredAccessLog(t *testing.T) {
	s, logs := newTestServer(t)
	do(t, s.Handler(), http.MethodGet, "/", map[string]string{requestIDHeader: "req-1"})

	var entry map[string]any
	if err := json.Unmarshal(bytes.TrimSpace(logs.Bytes()), &entry); err != nil {
		t.Fatalf("access log is not a single JSON line: %v\n%s", err, logs.String())
	}
	for k, v := range map[string]any{
		"msg": "request completed", "level": "INFO", "method": "GET", "path": "/",
		"route": "/", "status": float64(200), "request_id": "req-1",
	} {
		if entry[k] != v {
			t.Errorf("log field %s = %v, want %v", k, entry[k], v)
		}
	}
	if _, ok := entry["duration_ms"]; !ok {
		t.Error("log entry missing duration_ms")
	}
}

func TestProbeRequestsLoggedAtDebug(t *testing.T) {
	s, logs := newTestServer(t)
	do(t, s.Handler(), http.MethodGet, "/health", nil)
	if !strings.Contains(logs.String(), `"level":"DEBUG"`) {
		t.Fatalf("health probe should log at DEBUG, got %s", logs.String())
	}
}

func TestPanicRecovery(t *testing.T) {
	s, logs := newTestServer(t)
	h := s.instrument(http.HandlerFunc(func(http.ResponseWriter, *http.Request) { panic("boom") }))
	rr := do(t, h, http.MethodGet, "/", nil)
	if rr.Code != http.StatusInternalServerError {
		t.Fatalf("status = %d, want 500", rr.Code)
	}
	if !strings.Contains(logs.String(), "panic recovered") {
		t.Error("panic was not logged")
	}
}

func TestRouteLabel(t *testing.T) {
	cases := map[string]string{"": "unmatched", "GET /{$}": "/", "GET /health": "/health", "/metrics": "/metrics"}
	for in, want := range cases {
		if got := routeLabel(in); got != want {
			t.Errorf("routeLabel(%q) = %q, want %q", in, got, want)
		}
	}
}

// TestGracefulShutdown verifies that cancelling the context (what SIGTERM
// does in main) lets an in-flight request finish before Run returns.
func TestGracefulShutdown(t *testing.T) {
	s, logs := newTestServer(t, func(c *config.Config) { c.EnableFaultInjection = true })
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() { done <- s.Run(ctx, ln) }()

	base := "http://" + ln.Addr().String()
	waitHealthy(t, base)

	// Start a slow request, then trigger shutdown while it is in flight.
	result := make(chan int, 1)
	go func() {
		resp, err := testClient.Get(base + "/fault?status=503&delay=300ms")
		if err != nil {
			result <- -1
			return
		}
		_, _ = io.Copy(io.Discard, resp.Body)
		resp.Body.Close()
		result <- resp.StatusCode
	}()
	time.Sleep(100 * time.Millisecond)
	cancel()

	if code := <-result; code != http.StatusServiceUnavailable {
		t.Fatalf("in-flight request got %d, want it to complete with 503", code)
	}
	select {
	case err := <-done:
		if err != nil {
			t.Fatalf("Run returned error: %v", err)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("server did not shut down in time")
	}
	if !strings.Contains(logs.String(), "server stopped gracefully") {
		t.Error("missing graceful shutdown log line")
	}
	if resp, err := testClient.Get(base + "/health"); err == nil {
		resp.Body.Close()
		t.Error("server still accepting connections after shutdown")
	}
}

// testClient never reuses connections. With keep-alives, Go's Transport can
// park a spare connection it dialled but never used; http.Server.Shutdown
// waits up to 5s for such a never-used connection, which made the shutdown
// test flaky on slow CI runners.
var testClient = &http.Client{
	Timeout:   5 * time.Second,
	Transport: &http.Transport{DisableKeepAlives: true},
}

func waitHealthy(t *testing.T, base string) {
	t.Helper()
	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		if resp, err := testClient.Get(base + "/health"); err == nil {
			resp.Body.Close()
			if resp.StatusCode == http.StatusOK {
				return
			}
		}
		time.Sleep(20 * time.Millisecond)
	}
	t.Fatal("server never became healthy")
}
