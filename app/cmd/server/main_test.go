package main

import (
	"bytes"
	"context"
	"encoding/json"
	"log/slog"
	"net"
	"net/http"
	"net/http/httptest"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"
)

func TestRunRejectsInvalidConfig(t *testing.T) {
	err := run(context.Background(), func(k string) string {
		if k == "PORT" {
			return "not-a-port"
		}
		return ""
	}, &bytes.Buffer{})
	if err == nil || !strings.Contains(err.Error(), "PORT") {
		t.Fatalf("expected PORT validation error, got %v", err)
	}
}

func TestRunServesAndStopsOnCancel(t *testing.T) {
	port := freePort(t)
	env := map[string]string{"PORT": strconv.Itoa(port), "LOG_LEVEL": "debug", "APP_ENV": "test"}
	ctx, cancel := context.WithCancel(context.Background())
	var out safeBuffer
	done := make(chan error, 1)
	go func() { done <- run(ctx, func(k string) string { return env[k] }, &out) }()

	deadline := time.Now().Add(3 * time.Second)
	for healthcheck(func(k string) string { return env[k] }) != 0 {
		if time.Now().After(deadline) {
			t.Fatal("server did not become healthy")
		}
		time.Sleep(20 * time.Millisecond)
	}
	cancel()
	if err := <-done; err != nil {
		t.Fatalf("run returned %v", err)
	}

	// Every line written to stdout must be valid JSON with lower-case levels.
	for _, line := range strings.Split(strings.TrimSpace(out.String()), "\n") {
		var m map[string]any
		if err := json.Unmarshal([]byte(line), &m); err != nil {
			t.Fatalf("non-JSON log line %q: %v", line, err)
		}
		if m["service"] != "devops-task" || m["env"] != "test" {
			t.Errorf("missing static fields in %q", line)
		}
		if lvl, _ := m["level"].(string); lvl != strings.ToLower(lvl) {
			t.Errorf("level should be lower-case, got %q", lvl)
		}
	}
}

func TestHealthcheckFailsWhenUnhealthy(t *testing.T) {
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusServiceUnavailable)
	}))
	defer ts.Close()
	_, port, _ := net.SplitHostPort(strings.TrimPrefix(ts.URL, "http://"))
	if code := healthcheck(func(string) string { return port }); code != 1 {
		t.Fatalf("exit code = %d, want 1 for a 503 response", code)
	}
	if code := healthcheck(func(string) string { return strconv.Itoa(freePort(t)) }); code != 1 {
		t.Fatalf("exit code = %d, want 1 when nothing is listening", code)
	}
}

func TestLevelName(t *testing.T) {
	for lvl, want := range map[slog.Level]string{
		slog.LevelDebug: "debug", slog.LevelInfo: "info", slog.LevelWarn: "warn", slog.LevelError: "error",
	} {
		if got := levelName(lvl); got != want {
			t.Errorf("levelName(%v) = %q, want %q", lvl, got, want)
		}
	}
}

func freePort(t *testing.T) int {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	return ln.Addr().(*net.TCPAddr).Port
}

// safeBuffer is a bytes.Buffer safe for concurrent writes from server goroutines.
type safeBuffer struct {
	mu  sync.Mutex
	buf bytes.Buffer
}

func (b *safeBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.Write(p)
}

func (b *safeBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.String()
}
